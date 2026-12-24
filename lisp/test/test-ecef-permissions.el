;;; test-ecef-permissions.el --- ERT tests for permission caching, prompts, and revocation -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic Emacs --batch ERT tests for WebRTC permission cache
;; unification (camera+mic <-> camera/mic), background-tab prompt
;; formatting, and `ecef-clear-permissions'.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-permissions-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-permissions-test--dir))
(require 'ecef)

(defun ecef-permissions-test--drain-ui ()
  "Synchronously run all queued `ecef--ui-queue' thunks."
  (while ecef--ui-queue
    (ecef--ui-drain)))

(ert-deftest ecef-test-permission-camera-mic-satisfies-camera-and-mic ()
  "Granting camera+mic satisfies subsequent camera and mic requests for same origin."
  (let ((ecef-permission-memory nil)
        (ecef-permission-file nil)
        (ecef--permissions-loaded nil)
        (ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (replies nil)
        (prompts nil))
    (with-temp-buffer
      (cl-letf (((symbol-function 'ecef--ui-reply)
                 (lambda (vid serial accepted &optional _val)
                   (push (list vid serial accepted) replies)))
                ((symbol-function 'run-at-time)
                 (lambda (_time _rep _fn &rest _args) nil))
                ((symbol-function 'y-or-n-p)
                 (lambda (p) (push p prompts) t)))
        ;; Grant camera+mic
        (ecef--handle-permission 1 10 (current-buffer)
                                '(:origin "https://meet.example/" :permission "camera+mic"))
        (ecef-permissions-test--drain-ui)
        (should (= (length prompts) 1))
        (should (equal (car replies) '(1 10 t)))
        ;; Subsequent camera and mic for same origin require no prompt
        (ecef--handle-permission 1 11 (current-buffer)
                                '(:origin "https://meet.example/" :permission "camera"))
        (ecef--handle-permission 1 12 (current-buffer)
                                '(:origin "https://meet.example/" :permission "mic"))
        (ecef-permissions-test--drain-ui)
        (should (= (length prompts) 1))
        (should (equal (nth 1 replies) '(1 11 t)))
        (should (equal (nth 0 replies) '(1 12 t)))
        ;; Different origin still prompts
        (ecef--handle-permission 1 13 (current-buffer)
                                '(:origin "https://other.example/" :permission "camera"))
        (ecef-permissions-test--drain-ui)
        (should (= (length prompts) 2))
        (should (equal (car replies) '(1 13 t)))))))

(ert-deftest ecef-test-permission-camera-and-mic-satisfy-camera-mic ()
  "Granting camera and mic separately satisfies camera+mic for the same origin."
  (let ((ecef-permission-memory nil)
        (ecef-permission-file nil)
        (ecef--permissions-loaded nil)
        (ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (replies nil)
        (prompts 0))
    (with-temp-buffer
      (cl-letf (((symbol-function 'ecef--ui-reply)
                 (lambda (vid serial accepted &optional _val)
                   (push (list vid serial accepted) replies)))
                ((symbol-function 'run-at-time)
                 (lambda (_time _rep _fn &rest _args) nil))
                ((symbol-function 'y-or-n-p)
                 (lambda (_p) (setq prompts (1+ prompts)) t)))
        ;; Only camera granted -> camera+mic still prompts if requested alone
        (ecef--handle-permission 2 20 (current-buffer)
                                '(:origin "https://teams.example/" :permission "camera"))
        (ecef-permissions-test--drain-ui)
        (should (= prompts 1))
        (should-not (ecef--permission-lookup "https://teams.example/" "camera+mic"))
        ;; Grant mic as well -> camera+mic is now satisfied without prompting
        (ecef--handle-permission 2 21 (current-buffer)
                                '(:origin "https://teams.example/" :permission "mic"))
        (ecef-permissions-test--drain-ui)
        (should (= prompts 2))
        (ecef--handle-permission 2 22 (current-buffer)
                                '(:origin "https://teams.example/" :permission "camera+mic"))
        (ecef-permissions-test--drain-ui)
        (should (= prompts 2))
        (should (equal (car replies) '(2 22 t)))))))

(ert-deftest ecef-test-permission-camera-mic-overrides-prior-deny ()
  "Granting camera+mic clears an earlier single-device deny for that origin."
  (let ((ecef-permission-memory nil)
        (ecef-permission-file nil)
        (ecef--permissions-loaded nil))
    (ecef--permission-remember "https://jitsi.example/" "camera" 'deny)
    (should (eq (ecef--permission-lookup "https://jitsi.example/" "camera") 'deny))
    (ecef--permission-remember "https://jitsi.example/" "camera+mic" 'allow)
    (should (eq (ecef--permission-lookup "https://jitsi.example/" "camera") 'allow))
    (should (eq (ecef--permission-lookup "https://jitsi.example/" "mic") 'allow))))

(ert-deftest ecef-test-permission-deny-camera-mic-does-not-block-mic ()
  "Denying camera+mic does not implicitly deny a standalone mic request."
  (let ((ecef-permission-memory nil)
        (ecef-permission-file nil)
        (ecef--permissions-loaded nil))
    (ecef--permission-remember "https://call.example/" "camera+mic" 'deny)
    (should (eq (ecef--permission-lookup "https://call.example/" "camera+mic") 'deny))
    (should-not (ecef--permission-lookup "https://call.example/" "mic"))
    (should-not (ecef--permission-lookup "https://call.example/" "camera"))))

(ert-deftest ecef-test-permission-background-tab-prompt ()
  "Prompt from a background buffer includes both buffer name and origin."
  (let ((ecef-permission-memory nil)
        (ecef-permission-file nil)
        (ecef--permissions-loaded nil)
        (ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (seen-prompts nil)
        (fg-buf (get-buffer-create "*ecef-test-fg*"))
        (bg-buf (get-buffer-create "*ecef-test-bg-meet*")))
    (unwind-protect
        (cl-letf (((symbol-function 'window-buffer)
                   (lambda (&optional _w) fg-buf))
                  ((symbol-function 'ecef--ui-reply)
                   (lambda (_vid _serial _accepted &optional _val) nil))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _rep _fn &rest _args) nil))
                  ((symbol-function 'y-or-n-p)
                   (lambda (p) (push p seen-prompts) t)))
          ;; Background buffer prompt includes buffer name and origin
          (ecef--handle-permission 3 30 bg-buf
                                  '(:origin "https://meet.example/" :permission "mic"))
          (ecef-permissions-test--drain-ui)
          (let ((bg-prompt (car seen-prompts)))
            (should (string-match-p (regexp-quote "*ecef-test-bg-meet*") bg-prompt))
            (should (string-match-p (regexp-quote "https://meet.example/") bg-prompt))
            (should (string-match-p "wants to use your mic" bg-prompt)))
          ;; Foreground buffer prompt omits background-tab prefix
          (ecef--handle-permission 4 31 fg-buf
                                  '(:origin "https://fg.example/" :permission "camera"))
          (ecef-permissions-test--drain-ui)
          (let ((fg-prompt (car seen-prompts)))
            (should-not (string-match-p "Background tab" fg-prompt))
            (should (equal fg-prompt "https://fg.example/ wants to use your camera. Allow? "))))
      (kill-buffer fg-buf)
      (kill-buffer bg-buf))))

(ert-deftest ecef-test-clear-permissions-origin-prefix-and-all ()
  "Revoking permissions by origin, prefix, or all updates `ecef-permission-memory'."
  (let ((ecef-permission-file nil)
        (ecef--permissions-loaded t)
        (ecef-permission-memory
         '((("https://meet.example/" . "camera+mic") . allow)
           (("https://meet.example/" . "notifications") . allow)
           (("https://teams.example/" . "mic") . deny)
           (("https://teams.example.org/" . "camera") . allow))))
    ;; Exact origin removes only that origin
    (should (= (ecef-clear-permissions "https://meet.example/") 2))
    (should-not (ecef--permission-lookup "https://meet.example/" "camera"))
    (should (eq (ecef--permission-lookup "https://teams.example/" "mic") 'deny))
    ;; Exact match does not clobber another origin sharing the same prefix
    (should (= (ecef-clear-permissions "https://teams.example/") 1))
    (should-not (ecef--permission-lookup "https://teams.example/" "mic"))
    (should (eq (ecef--permission-lookup "https://teams.example.org/" "camera") 'allow))
    ;; Prefix match when no exact match exists
    (should (= (ecef-clear-permissions "https://teams.example") 1))
    (should-not ecef-permission-memory)
    ;; Clearing empty memory returns 0 safely
    (should (= (ecef-clear-permissions) 0))))

(ert-deftest ecef-test-clear-permissions-interactive ()
  "Interactive `ecef-clear-permissions' supports completing-read, empty=all, and prefix arg."
  (let ((ecef-permission-file nil)
        (ecef--permissions-loaded t)
        (ecef-permission-memory
         '((("https://a.example/" . "camera") . allow)
           (("https://b.example/" . "mic") . allow)))
        (prompted 0))
    ;; Selecting a single origin via completing-read
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt _coll &rest _args)
                 (setq prompted (1+ prompted))
                 "https://a.example/")))
      (call-interactively #'ecef-clear-permissions)
      (should (= prompted 1))
      (should-not (ecef--permission-lookup "https://a.example/" "camera"))
      (should (eq (ecef--permission-lookup "https://b.example/" "mic") 'allow)))
    ;; Empty input clears all remaining
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt _coll &rest _args)
                 (setq prompted (1+ prompted))
                 "")))
      (call-interactively #'ecef-clear-permissions)
      (should (= prompted 2))
      (should-not ecef-permission-memory))
    ;; Prefix arg clears all without prompting
    (setq ecef-permission-memory '((("https://c.example/" . "camera") . allow)))
    (let ((current-prefix-arg '(4)))
      (cl-letf (((symbol-function 'completing-read)
                 (lambda (&rest _args)
                   (error "Should not prompt with prefix arg"))))
        (call-interactively #'ecef-clear-permissions)
        (should-not ecef-permission-memory)))))

(ert-deftest ecef-test-desktop-media-default-selection ()
  "`ecef--handle-desktop-media' passes first choice as default with require-match."
  (let ((ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (replies nil)
        (captured nil)
        (buf (get-buffer-create "*ecef-test-dm*")))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--ui-reply)
                   (lambda (vid serial accepted &optional val)
                     (push (list vid serial accepted val) replies)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _rep _fn &rest _args) nil))
                  ((symbol-function 'completing-read)
                   (lambda (prompt coll pred require-match init hist def &rest _rest)
                     (setq captured (list prompt coll pred require-match init hist def))
                     ;; Simulate pressing RET with empty input -> completing-read returns DEF.
                     def)))
          (ecef--handle-desktop-media
           5 50 buf
           '(:screens ((:index 0 :name "Screen 1"))
             :windows ((:index 2 :name "Emacs"))))
          (ecef-permissions-test--drain-ui)
          (should captured)
          (should (string-match-p "Share screen or window" (nth 0 captured)))
          (should (string-match-p "Screen: Screen 1" (nth 0 captured)))
          (should (eq (nth 3 captured) t))
          (should (equal (nth 6 captured) "Screen: Screen 1"))
          (should (equal (car replies)
                         '(5 50 t (:type "screen" :index 0)))))
      (kill-buffer buf))))

(ert-deftest ecef-test-desktop-media-wayland-portal ()
  "`ecef--handle-desktop-media' offers 2-choice portal picker when `:wayland_portal' is non-nil."
  (let ((ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (replies nil)
        (captured nil)
        (buf (get-buffer-create "*ecef-test-dm-wl*")))
    (unwind-protect
        (cl-letf (((symbol-function 'ecef--ui-reply)
                   (lambda (vid serial accepted &optional val)
                     (push (list vid serial accepted val) replies)))
                  ((symbol-function 'run-at-time)
                   (lambda (_time _rep _fn &rest _args) nil))
                  ((symbol-function 'completing-read)
                   (lambda (prompt coll pred require-match init hist def &rest _rest)
                     (setq captured (list prompt coll pred require-match init hist def))
                     def)))
          (ecef--handle-desktop-media
           7 70 buf
           '(:wayland_portal t :screens nil :windows nil))
          (ecef-permissions-test--drain-ui)
          (should captured)
          (should (equal (mapcar #'car (nth 1 captured))
                         '("Screen (system portal)" "Window (system portal)")))
          (should (eq (nth 3 captured) t))
          (should (equal (nth 6 captured) "Screen (system portal)"))
          (should (equal (car replies)
                         '(7 70 t (:type "screen" :index 0 :media_id "screen:-1:0"))))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_prompt _coll &rest _rest)
                       "Window (system portal)")))
            (ecef--handle-desktop-media
             7 71 buf
             '(:wayland_portal t :screens nil :windows nil))
            (ecef-permissions-test--drain-ui)
            (should (equal (car replies)
                           '(7 71 t (:type "window" :index 0 :media_id "window:0:0"))))))
      (kill-buffer buf))))

(ert-deftest ecef-test-geolocation-gated-by-defcustom ()
  "`ecef--handle-permission' denies geolocation when `ecef-enable-geolocation' is nil."
  (let ((ecef-permission-memory nil)
        (ecef-permission-file nil)
        (ecef--permissions-loaded nil)
        (ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (replies nil)
        (prompts 0))
    (with-temp-buffer
      (cl-letf (((symbol-function 'ecef--ui-reply)
                 (lambda (vid serial accepted &optional _val)
                   (push (list vid serial accepted) replies)))
                ((symbol-function 'run-at-time)
                 (lambda (_time _rep _fn &rest _args) nil))
                ((symbol-function 'y-or-n-p)
                 (lambda (_p) (setq prompts (1+ prompts)) t)))
        (let ((ecef-enable-geolocation nil))
          (ecef--handle-permission 6 60 (current-buffer)
                                  '(:origin "https://geo.example/" :permission "geolocation"))
          (ecef-permissions-test--drain-ui)
          (should (= prompts 0))
          (should (equal (car replies) '(6 60 nil))))
        (let ((ecef-enable-geolocation t))
          (ecef--handle-permission 6 61 (current-buffer)
                                  '(:origin "https://geo.example/" :permission "geolocation"))
          (ecef-permissions-test--drain-ui)
          (should (= prompts 1))
          (should (equal (car replies) '(6 61 t))))))))

(ert-deftest ecef-test-permission-persistence-roundtrip ()
  "Remembered permissions persist atomically with 0600 modes across simulated restarts."
  (let* ((tmp-dir (make-temp-file "ecef-perm-persist-" t))
         (perm-file (expand-file-name "nested/ecef-permissions.eld" tmp-dir)))
    (unwind-protect
        (progn
          ;; Session 1: grant and deny permissions, verify file written with 0600
          (let ((ecef-permission-file perm-file)
                (ecef-permission-memory nil)
                (ecef--permissions-loaded nil))
            (ecef--permission-remember "https://meet.example/" "camera+mic" 'allow)
            (ecef--permission-remember "https://chat.example/" "notifications" 'deny)
            (should (file-exists-p perm-file))
            (should (eql (file-modes perm-file) #o600)))
          ;; Session 2 (simulated restart): wipe memory and loaded flag, lazy-reload
          (let ((ecef-permission-file perm-file)
                (ecef-permission-memory nil)
                (ecef--permissions-loaded nil))
            (should (eq (ecef--permission-lookup "https://meet.example/" "camera") 'allow))
            (should (eq (ecef--permission-lookup "https://meet.example/" "mic") 'allow))
            (should (eq (ecef--permission-lookup "https://chat.example/" "notifications") 'deny))
            ;; Revoking one origin updates disk too
            (should (= (ecef-clear-permissions "https://chat.example/") 1)))
          ;; Session 3: verify revocation persisted
          (let ((ecef-permission-file perm-file)
                (ecef-permission-memory nil)
                (ecef--permissions-loaded nil))
            (should (eq (ecef--permission-lookup "https://meet.example/" "camera") 'allow))
            (should-not (ecef--permission-lookup "https://chat.example/" "notifications")))
          ;; Nil `ecef-permission-file' disables disk persistence
          (let ((ecef-permission-file nil)
                (ecef-permission-memory nil)
                (ecef--permissions-loaded nil))
            (ecef--permission-remember "https://ephemeral.example/" "mic" 'allow)
            (should (eq (ecef--permission-lookup "https://ephemeral.example/" "mic") 'allow))))
      (delete-directory tmp-dir t))))

(ert-deftest ecef-test-site-settings-buffer-and-actions ()
  "`ecef-site-settings' renders entries and supports revoke, clear, and refresh."
  (let* ((tmp-dir (make-temp-file "ecef-site-settings-" t))
         (perm-file (expand-file-name "ecef-permissions.eld" tmp-dir))
         (ecef-permission-file perm-file)
         (ecef--permissions-loaded t)
         (ecef-permission-memory
          '((("https://alpha.example/" . "camera") . allow)
            (("https://beta.example/" . "notifications") . deny)))
         (sent-clears nil))
    (unwind-protect
        (cl-letf (((symbol-function 'pop-to-buffer)
                   (lambda (b &rest _) (set-buffer b) b))
                  ((symbol-function 'ecef-module-send) #'ignore)
                  ((symbol-function 'ecef--send)
                   (lambda (vid type &optional plist _ser _flags)
                     (push (list vid type plist) sent-clears))))
          (let ((ecef--pipe-process (make-pipe-process :name "ecef-test-sites-pipe" :noquery t)))
            (unwind-protect
                (let ((buf (ecef-site-settings)))
                  (should (buffer-live-p buf))
                  (should (equal (buffer-name buf) "*ecef-site-settings*"))
                  (with-current-buffer buf
                    (should (derived-mode-p 'ecef-site-settings-mode))
                    (let ((txt (buffer-string)))
                      (should (string-match-p (regexp-quote "https://alpha.example/") txt))
                      (should (string-match-p "camera" txt))
                      (should (string-match-p "allow" txt))
                      (should (string-match-p (regexp-quote "https://beta.example/") txt))
                      (should (string-match-p "notifications" txt))
                      (should (string-match-p "deny" txt)))
                    ;; Keybindings exist in mode map
                    (should (eq (lookup-key ecef-site-settings-mode-map (kbd "d"))
                                #'ecef-site-settings-revoke))
                    (should (eq (lookup-key ecef-site-settings-mode-map (kbd "D"))
                                #'ecef-site-settings-clear))
                    (should (eq (lookup-key ecef-site-settings-mode-map (kbd "g"))
                                #'ecef-site-settings-refresh))
                    ;; Revoke entry at point (sorted by Origin -> alpha is first row)
                    (goto-char (point-min))
                    (ecef-site-settings-revoke)
                    (should-not (ecef--permission-lookup "https://alpha.example/" "camera"))
                    (should (eq (ecef--permission-lookup "https://beta.example/" "notifications") 'deny))
                    (should-not (string-match-p (regexp-quote "https://alpha.example/") (buffer-string)))
                    (should (string-match-p (regexp-quote "https://beta.example/") (buffer-string)))
                    (should (cl-some (lambda (ev)
                                       (and (= (nth 1 ev) ecef--cmd-clear-permissions)
                                            (equal (plist-get (nth 2 ev) :origin)
                                                   "https://alpha.example/")))
                                     sent-clears))
                    ;; Refresh picks up out-of-band permission changes
                    (ecef--permission-remember "https://gamma.example/" "mic" 'allow)
                    (ecef-site-settings-refresh)
                    (should (string-match-p (regexp-quote "https://gamma.example/") (buffer-string)))
                    ;; Clear all removes remaining entries
                    (ecef-site-settings-clear)
                    (should-not ecef-permission-memory)
                    (should (string-empty-p (string-trim (buffer-string))))))
              (when (process-live-p ecef--pipe-process)
                (delete-process ecef--pipe-process))
              (when-let* ((b (get-buffer "*ecef-site-settings*")))
                (kill-buffer b)))))
      (delete-directory tmp-dir t))))

(ert-deftest ecef-test-ui-drain-defers-inside-accept-process-output ()
  "`ecef--ui-drain' defers prompts inside `accept-process-output' while IPC events still flow."
  (let ((ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (ecef--js-callbacks (make-hash-table :test 'eql))
        (js-res nil)
        (ran-inside-filter nil)
        (ran-after-filter nil)
        (in-filter nil)
        (requeued-delay nil))
    (puthash 77 (cons (current-buffer) (lambda (val _err) (setq js-res val))) ecef--js-callbacks)
    (let* ((process-environment
            (cl-remove-if (lambda (s) (string-prefix-p "LD_PRELOAD=" s))
                          process-environment))
           (p (make-process
               :name "ecef-test-filter-defer"
               :command (list "sh" "-c" "echo hi; sleep 0.15")
              :noquery t
              :filter
              (lambda (_p _s)
                (setq in-filter t)
                (ecef--ui-enqueue
                 (lambda ()
                   (if in-filter
                       (setq ran-inside-filter t)
                     (setq ran-after-filter t))))
                ;; Non-prompt IPC events (e.g. JS_RESULT) must still complete
                ;; immediately even while a UI prompt is deferred.
                (ecef--dispatch ecef--evt-js-result 1 77 '(:ok t :value "SYNC_JS_OK"))
                (dotimes (_ 3) (accept-process-output nil 0.05))
                (setq in-filter nil)))))
      (unwind-protect
          (accept-process-output nil 0.25)
        (when (process-live-p p) (delete-process p))))
    ;; JS_RESULT completed immediately inside the filter; prompt was deferred.
    (should (equal js-res "SYNC_JS_OK"))
    (should-not ran-inside-filter)
    (should (= (length ecef--ui-queue) 1))
    ;; Once back outside accept-process-output, draining executes immediately.
    (cl-letf (((symbol-function 'run-at-time)
               (lambda (time _rep _fn &rest _args) (setq requeued-delay time))))
      (ecef--ui-drain))
    (should ran-after-filter)
    (should-not ecef--ui-queue)
    (should-not requeued-delay)
    ;; External-scheme prompt must also route through `ecef--ui-queue' so it
    ;; inherits the same `accept-process-output' deferral guard.
    (let ((ecef--ui-queue nil)
          (ecef--ui-asking nil)
          (replied nil))
      (cl-letf (((symbol-function 'ecef--ui-reply)
                 (lambda (vid ser acc &optional _v) (setq replied (list vid ser acc))))
                ((symbol-function 'run-at-time) #'ignore))
        (ecef--handle-external-scheme
         1 88 nil '(:url "mailto:a@b.example" :scheme "mailto"))
        (should-not replied)
        (should (= (length ecef--ui-queue) 1))))))

(ert-deftest ecef-test-external-scheme-uses-ui-focus-and-no-reply ()
  "B2: `ecef--handle-external-scheme' unfocuses view before prompt and sends no `UI_REPLY'."
  (let ((ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (ecef--ui-refocus nil)
        (ecef--ui-drain-timer nil)
        (events nil)
        (replied nil)
        (launched nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (setq-local ecef--insert t)
        (cl-letf (((symbol-function 'ecef--ui-reply)
                   (lambda (&rest args) (push args replied)))
                  ((symbol-function 'ecef--set-buffer-focus)
                   (lambda (b focus)
                     (push (list :focus b focus) events)
                     (when (buffer-live-p b)
                       (with-current-buffer b (setq ecef--insert focus)))))
                  ((symbol-function 'ecef--ewm-p) (lambda () nil))
                  ((symbol-function 'window-buffer) (lambda (&optional _w) buf))
                  ((symbol-function 'run-at-time) #'ignore)
                  ((symbol-function 'y-or-n-p)
                   (lambda (prompt)
                     (push (list :prompt prompt ecef--insert) events)
                     t))
                  ((symbol-function 'start-process)
                   (lambda (_name _buf prog &rest args)
                     (setq launched (cons prog args)))))
          (ecef--handle-external-scheme
           1 88 buf '(:url "mailto:test@example.com" :scheme "mailto"))
          (should-not replied)
          (ecef-permissions-test--drain-ui)
          (should-not replied)
          (should (equal launched '("xdg-open" "mailto:test@example.com")))
          (let ((seq (nreverse events)))
            (should (equal (nth 0 seq) (list :focus buf nil)))
            (should (eq (car (nth 1 seq)) :prompt))
            (should-not (nth 2 (nth 1 seq)))
            (should (equal (nth 2 seq) (list :focus buf t)))))))))

(ert-deftest ecef-test-permission-save-io-error-keeps-allow ()
  "S2: Disk error in `ecef--permissions-save' warns but keeps permission accepted."
  (let ((ecef-permission-memory nil)
        (ecef-permission-file "/dev/null/ecef-unwritable/permissions.el")
        (ecef--permissions-loaded t)
        (ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (replies nil)
        (warnings nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (cl-letf (((symbol-function 'ecef--ui-reply)
                   (lambda (vid ser acc &optional val)
                     (push (list vid ser acc val) replies)))
                  ((symbol-function 'display-warning)
                   (lambda (type msg &optional level &rest _rest)
                     (push (list type msg level) warnings)))
                  ((symbol-function 'ecef--ewm-p) (lambda () nil))
                  ((symbol-function 'run-at-time) #'ignore)
                  ((symbol-function 'y-or-n-p) (lambda (_p) t)))
          (ecef--handle-permission
           7 91 buf '(:origin "https://iofail.example/" :permission "mic"))
          (ecef-permissions-test--drain-ui)
          (should (equal replies '((7 91 t nil))))
          (should (eq (ecef--permission-lookup "https://iofail.example/" "mic") 'allow))
          (should (= (length warnings) 1))
          (should (eq (nth 0 (car warnings)) 'ecef))
          (should (eq (nth 2 (car warnings)) :warning)))))))

(ert-deftest ecef-test-ui-drain-single-timer-guard ()
  "Enqueuing K prompts while deferred creates at most one active drain timer."
  (let ((ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (ecef--ui-drain-timer nil)
        (minibuf-active t)
        (created-timers nil)
        (ran nil)
        (orig-run-at-time (symbol-function 'run-at-time)))
    (unwind-protect
        (cl-letf (((symbol-function 'active-minibuffer-window)
                   (lambda () minibuf-active))
                  ((symbol-function 'run-at-time)
                   (lambda (time rep fn &rest args)
                     (let ((tm (apply orig-run-at-time time rep fn args)))
                       (push tm created-timers)
                       tm))))
          ;; Enqueue 5 prompts while minibuffer is active -> at most 1 timer.
          (dotimes (i 5)
            (let ((n i))
              (ecef--ui-enqueue (lambda () (push n ran)))))
          (should (= (length ecef--ui-queue) 5))
          (should (<= (length created-timers) 1))
          (should (= (length created-timers) 1))
          (should (timerp ecef--ui-drain-timer))
          ;; Drain fires while minibuffer is still active -> reschedules 1 timer.
          (ecef--ui-drain)
          (should (null ran))
          (should (= (length created-timers) 2))
          (should (timerp ecef--ui-drain-timer))
          ;; Enqueue 3 more prompts while the 50 ms backoff timer is pending ->
          ;; no additional timers created.
          (dotimes (i 3)
            (let ((n (+ 5 i)))
              (ecef--ui-enqueue (lambda () (push n ran)))))
          (should (= (length ecef--ui-queue) 8))
          (should (= (length created-timers) 2))
          ;; Minibuffer closes -> draining runs all 8 prompts in FIFO order.
          (setq minibuf-active nil)
          (while ecef--ui-queue
            (ecef--ui-drain))
          (should (equal (nreverse ran) '(0 1 2 3 4 5 6 7)))
          (should-not ecef--ui-drain-timer))
      (dolist (tm created-timers)
        (when (timerp tm) (cancel-timer tm)))
      (when (timerp ecef--ui-drain-timer)
        (cancel-timer ecef--ui-drain-timer)))))

(ert-deftest ecef-test-site-settings-revoke-sends-permission-key ()
  "Revoking a single row sends both :origin and :permission to the host."
  (let ((ecef-permission-memory
         '((("https://meet.example" . "camera") . allow)
           (("https://meet.example" . "notifications") . allow)))
        (ecef-permission-file nil)
        (ecef--permissions-loaded t)
        (ecef--pipe-process 'fake-proc)
        (sent nil))
    (with-temp-buffer
      (ecef-site-settings-mode)
      (tabulated-list-print t)
      (goto-char (point-min))
      (while (and (not (eobp))
                  (not (equal (tabulated-list-get-id)
                              '("https://meet.example" . "notifications"))))
        (forward-line 1))
      (should (equal (tabulated-list-get-id)
                     '("https://meet.example" . "notifications")))
      (cl-letf (((symbol-function 'process-live-p) (lambda (_p) t))
                ((symbol-function 'ecef-module-send) #'ignore)
                ((symbol-function 'ecef--send)
                 (lambda (vid cmd payload &optional _serial _flags)
                   (push (list vid cmd payload) sent))))
        (ecef-site-settings-revoke)
        (should (equal (car sent)
                       (list 0 ecef--cmd-clear-permissions
                             '(:origin "https://meet.example" :permission "notifications"))))
        (should (eq (ecef--permission-lookup "https://meet.example" "camera") 'allow))
        (should-not (ecef--permission-lookup "https://meet.example" "notifications"))))))

(ert-deftest ecef-test-desktop-media-unavailable-notifies-once ()
  "Missing ScreenCast portal notice displays user-facing hint once without replying."
  (let ((ecef--portal-unavailable-notified nil)
        (ecef--views (make-hash-table :test 'eql))
        (msgs nil)
        (replied nil))
    (with-temp-buffer
      (puthash 1 (current-buffer) ecef--views)
      (cl-letf (((symbol-function 'message)
                 (lambda (fmt &rest args) (push (apply #'format fmt args) msgs)))
                ((symbol-function 'ecef--ui-reply)
                 (lambda (&rest args) (push args replied))))
        (let ((data '(:kind "desktop_media_unavailable"
                      :message "Screen sharing unavailable: Try: systemctl --user restart xdg-desktop-portal-gnome xdg-desktop-portal"
                      :detail "No such interface")))
          (ecef--handle-ui-request 1 0 data)
          (ecef--handle-ui-request 1 0 data)
          (should (= (length msgs) 1))
          (should (string-match-p "systemctl --user restart xdg-desktop-portal-gnome" (car msgs)))
          (should (null replied)))))))

(ert-deftest ecef-test-pointer-lock-accept-enters-insert-mode ()
  "Accepting pointer-lock from page mode focuses the view before replying.
Covers the race where `UI_REQUEST' for pointer-lock beats `__ecef_focus_click'
so `ecef--insert' is nil when the prompt opens, both interactively and cached.
Denial and non-pointer-lock permissions leave focus unchanged."
  (let ((ecef-permission-memory nil)
        (ecef-permission-file nil)
        (ecef--permissions-loaded t)
        (ecef--ui-queue nil)
        (ecef--ui-asking nil)
        (ecef--ui-refocus nil)
        (events nil))
    (with-temp-buffer
      (let ((buf (current-buffer)))
        (setq-local ecef--insert nil)
        (cl-letf (((symbol-function 'window-buffer) (lambda (&optional _w) buf))
                  ((symbol-function 'ecef--ewm-p) (lambda () nil))
                  ((symbol-function 'run-at-time) #'ignore)
                  ((symbol-function 'ecef--set-buffer-focus)
                   (lambda (b foc)
                     (push (list 'focus (eq b buf) foc) events)
                     (with-current-buffer b (setq ecef--insert foc))))
                  ((symbol-function 'ecef--ui-reply)
                   (lambda (vid ser acc &optional _val)
                     (push (list 'reply vid ser acc) events)))
                  ((symbol-function 'y-or-n-p) (lambda (_p) t)))
          ;; 1. Interactive accept while `ecef--insert' is nil: focus BEFORE reply.
          (ecef--handle-permission
           5 10 buf '(:origin "http://localhost:8080" :permission "pointer-lock"))
          (ecef-permissions-test--drain-ui)
          (should (equal (nreverse events)
                         '((focus t t) (reply 5 10 t))))
          (should (eq ecef--insert t))
          (should-not ecef--ui-refocus)
          ;; 2. Cached allow while `ecef--insert' is nil: focus BEFORE reply.
          (setq events nil
                ecef--insert nil)
          (ecef--handle-permission
           5 11 buf '(:origin "http://localhost:8080" :permission "pointer-lock"))
          (should (equal (nreverse events)
                         '((focus t t) (reply 5 11 t))))
          (should (eq ecef--insert t))
          ;; 3. Interactive deny while `ecef--insert' is nil: does NOT focus.
          (setq events nil
                ecef--insert nil)
          (cl-letf (((symbol-function 'y-or-n-p) (lambda (_p) nil)))
            (ecef--handle-permission
             5 12 buf '(:origin "http://127.0.0.1:8080" :permission "pointer-lock"))
            (ecef-permissions-test--drain-ui))
          (should (equal (nreverse events)
                         '((reply 5 12 nil))))
          (should-not ecef--insert)
          ;; 4. Non-pointer-lock accept while `ecef--insert' is nil: does NOT focus.
          (setq events nil
                ecef--insert nil)
          (ecef--handle-permission
           5 13 buf '(:origin "http://localhost:8080" :permission "clipboard"))
          (ecef-permissions-test--drain-ui)
          (should (equal (nreverse events)
                         '((reply 5 13 t))))
          (should-not ecef--insert))))))

(provide 'test-ecef-permissions)
;;; test-ecef-permissions.el ends here
