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
  (let ((ecef-permission-memory nil))
    (ecef--permission-remember "https://jitsi.example/" "camera" 'deny)
    (should (eq (ecef--permission-lookup "https://jitsi.example/" "camera") 'deny))
    (ecef--permission-remember "https://jitsi.example/" "camera+mic" 'allow)
    (should (eq (ecef--permission-lookup "https://jitsi.example/" "camera") 'allow))
    (should (eq (ecef--permission-lookup "https://jitsi.example/" "mic") 'allow))))

(ert-deftest ecef-test-permission-deny-camera-mic-does-not-block-mic ()
  "Denying camera+mic does not implicitly deny a standalone mic request."
  (let ((ecef-permission-memory nil))
    (ecef--permission-remember "https://call.example/" "camera+mic" 'deny)
    (should (eq (ecef--permission-lookup "https://call.example/" "camera+mic") 'deny))
    (should-not (ecef--permission-lookup "https://call.example/" "mic"))
    (should-not (ecef--permission-lookup "https://call.example/" "camera"))))

(ert-deftest ecef-test-permission-background-tab-prompt ()
  "Prompt from a background buffer includes both buffer name and origin."
  (let ((ecef-permission-memory nil)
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
  (let ((ecef-permission-memory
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
  (let ((ecef-permission-memory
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

(provide 'test-ecef-permissions)
;;; test-ecef-permissions.el ends here
