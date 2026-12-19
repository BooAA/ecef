;;; test-ecef-parity.el --- ERT tests for ecef keymap and commands -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Verifies `ecef-page-mode-map' keybindings,
;; `ecef-unfocus-keys' default, navigation/buffer commands, `ecef-hints-hover',
;; `ecef-focus-input', and all five public hooks.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-parity-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-parity-test--dir))
(require 'ecef)
(require 'ecef-hints)

(defun ecef-parity-test--flatten-map (map &optional prefix)
  "Return sorted alist of (KEY-DESC . COMMAND) for all bindings in MAP.
PREFIX is the accumulated event vector for sub-keymaps."
  (let ((acc nil))
    (map-keymap
     (lambda (ev def)
       (let ((seq (vconcat prefix (vector ev))))
         (cond
          ((keymapp def)
           (setq acc (nconc (ecef-parity-test--flatten-map def seq) acc)))
          (def
           (push (cons (key-description seq) def) acc)))))
     map)
    (sort acc (lambda (a b) (string< (car a) (car b))))))

(ert-deftest ecef-test-parity-keymap-diff ()
  "Verify core bindings and conditional `<escape>' in `ecef-page-mode-map'.
The `[escape]' menu-item binding to `ecef-exit-fullscreen' is active
only while `ecef--fullscreen-state' is non-nil (needed for EXWM/EWM
where only `ecef-page-mode-map' is active)."
  (let ((ecef-flat (ecef-parity-test--flatten-map ecef-page-mode-map)))
    (should (assoc "j" ecef-flat))
    (should (assoc "k" ecef-flat))
    (should (assoc "f" ecef-flat))
    (should (assoc "F" ecef-flat))
    (should (assoc "o" ecef-flat))
    (should (assoc "r" ecef-flat))
    (should (assoc "/" ecef-flat))
    (should (assoc "<escape>" ecef-flat))
    (let ((ecef--fullscreen-state nil))
      (should-not (lookup-key ecef-page-mode-map [escape])))
    (let ((ecef--fullscreen-state 'toplevel))
      (should (eq (lookup-key ecef-page-mode-map [escape]) #'ecef-exit-fullscreen)))))

(ert-deftest ecef-test-parity-unfocus-keys-default ()
  "Default `ecef-unfocus-keys' includes both `C-g' and `<escape>'."
  (should (equal (default-value 'ecef-unfocus-keys) '("C-g" "<escape>"))))

(ert-deftest ecef-test-parity-url-and-clipboard-commands ()
  "Test `ecef-edit-url', `ecef-open-clipboard', `ecef-url-up', `ecef-url-root'."
  (let ((sent nil))
    (cl-letf (((symbol-function 'ecef--send)
               (lambda (vid type &optional plist _ser _flags)
                 (push (list vid type plist) sent)))
              ((symbol-function 'ecef--apply-site-user-agent) #'ignore))
      (with-temp-buffer
        (ecef-mode)
        (setq ecef--id 7
              ecef--url "https://example.com/a/b/c?x=1#frag")

        ;; ecef-url-up (1 level and 2 levels)
        (ecef-url-up 1)
        (should (equal ecef--url "https://example.com/a/b/"))
        (ecef-url-up 2)
        (should (equal ecef--url "https://example.com/"))

        ;; ecef-url-root
        (setq ecef--url "https://example.com/deep/path/page.html")
        (ecef-url-root)
        (should (equal ecef--url "https://example.com/"))

        ;; ecef-edit-url passes current URL as initial input
        (let ((got-initial nil))
          (cl-letf (((symbol-function 'completing-read)
                     (lambda (_p _c &optional _pred _rm initial &rest _)
                       (setq got-initial initial)
                       "https://edited.example.com/")))
            (call-interactively #'ecef-edit-url)
            (should (equal got-initial "https://example.com/"))
            (should (equal ecef--url "https://edited.example.com/"))))

        ;; ecef-open-clipboard (current buffer and new buffer)
        (let ((kill-ring '("https://clip.example.com/"))
              (new-urls nil))
          (ecef-open-clipboard)
          (should (equal ecef--url "https://clip.example.com/"))
          (cl-letf (((symbol-function 'ecef-new)
                     (lambda (u) (push u new-urls))))
            (ecef-open-clipboard-new-buffer)
            (should (equal new-urls '("https://clip.example.com/")))))))))

(ert-deftest ecef-test-parity-buffer-cycling-and-close ()
  "Test `ecef-next-buffer', `ecef-previous-buffer', and `ecef-close'."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil))
    (cl-letf (((symbol-function 'ecef--send) #'ignore)
              ((symbol-function 'ecef--install-hooks) #'ignore)
              ((symbol-function 'ecef--remove-hooks) #'ignore))
      (let ((b1 (ecef--create-buffer 101 "https://one.test"))
            (b2 (ecef--create-buffer 102 "https://two.test"))
            (b3 (ecef--create-buffer 103 "https://three.test")))
        (unwind-protect
            (progn
              (should (equal (ecef--buffer-list) (list b1 b2 b3)))
              (switch-to-buffer b1)
              (ecef-next-buffer)
              (should (eq (current-buffer) b2))
              (ecef-next-buffer)
              (should (eq (current-buffer) b3))
              (ecef-next-buffer)
              (should (eq (current-buffer) b1))
              (ecef-previous-buffer)
              (should (eq (current-buffer) b3))
              ;; ecef-close kills without asking and removes from ecef--buffers
              (ecef-close)
              (should-not (buffer-live-p b3))
              (should (equal (ecef--buffer-list) (list b1 b2))))
          (dolist (b (list b1 b2 b3))
            (when (buffer-live-p b)
              (with-current-buffer b (setq ecef--id nil))
              (kill-buffer b))))))))

(ert-deftest ecef-test-parity-focus-input-and-hints-hover ()
  "Test `ecef-focus-input' and `ecef-hints-hover'."
  (let ((sent nil)
        (focused nil))
    (cl-letf (((symbol-function 'ecef--send)
               (lambda (vid type &optional plist _ser _flags)
                 (push (list vid type plist) sent)))
              ((symbol-function 'ecef-insert-mode)
               (lambda () (setq focused t)))
              ((symbol-function 'ecef--eval-js)
               (lambda (_vid _code &optional cb _world)
                 (when cb (funcall cb t nil))
                 1)))
      (with-temp-buffer
        (ecef-mode)
        (setq ecef--id 9)
        (set-window-buffer (selected-window) (current-buffer))
        (ecef-focus-input 1)
        (should focused)
        ;; ecef-hints-hover activates pointer-move
        (ecef-hints--act "hover" '(:x 120 :y 240) 9)
        (should (cl-some (lambda (ev)
                           (and (= (nth 0 ev) 9)
                                (= (nth 1 ev) ecef--cmd-pointer-move)
                                (= (plist-get (nth 2 ev) :x) 120.0)
                                (= (plist-get (nth 2 ev) :y) 240.0)))
                         sent))))))

(ert-deftest ecef-test-parity-public-hooks ()
  "Test all five public hooks (`ecef-new-hook', `ecef-load-finished-hook', etc.)."
  (let ((ecef--views (make-hash-table :test 'eql))
        (ecef--buffers nil)
        (events nil)
        (ecef-new-hook nil)
        (ecef-load-finished-hook nil)
        (ecef-title-changed-functions nil)
        (ecef-uri-changed-functions nil)
        (ecef-progress-changed-functions nil))
    (add-hook 'ecef-new-hook (lambda () (push (list 'new (current-buffer)) events)))
    (add-hook 'ecef-load-finished-hook (lambda () (push (list 'loaded (current-buffer)) events)))
    (add-hook 'ecef-title-changed-functions (lambda (ti) (push (list 'title ti) events)))
    (add-hook 'ecef-uri-changed-functions (lambda (u) (push (list 'uri u) events)))
    (add-hook 'ecef-progress-changed-functions (lambda (p) (push (list 'progress p) events)))
    (cl-letf (((symbol-function 'ecef--ensure) #'ignore)
              ((symbol-function 'ecef--send) #'ignore)
              ((symbol-function 'ecef--install-hooks) #'ignore)
              ((symbol-function 'ecef--remove-hooks) #'ignore)
              ((symbol-function 'ecef--schedule-place) #'ignore)
              ((symbol-function 'ecef--apply-site-user-agent) #'ignore)
              ((symbol-function 'ecef-scroll-init) #'ignore))
      (let* ((ecef-embed-mode 'reparent)
             (buf (ecef-new "https://hooks.test/"))
             (vid (buffer-local-value 'ecef--id buf)))
        (unwind-protect
            (progn
              (ecef--dispatch ecef--evt-title vid 0 '(:title "Hook Title"))
              (ecef--dispatch ecef--evt-url vid 0 '(:url "https://hooks.test/final"))
              (ecef--dispatch ecef--evt-load-progress vid 0 '(:progress 75))
              (ecef--dispatch ecef--evt-load-state vid 0 '(:state "succeeded"))
              (should (equal (nreverse events)
                             (list (list 'new buf)
                                   '(title "Hook Title")
                                   '(uri "https://hooks.test/final")
                                   '(progress 75)
                                   (list 'loaded buf)))))
          (when (buffer-live-p buf)
            (with-current-buffer buf (setq ecef--id nil))
            (kill-buffer buf)))))))

(ert-deftest ecef-test-parity-mouse-back-forward-bindings ()
  "Verify `[mouse-8]' and `[mouse-9]' bindings in `ecef-page-mode-map'."
  (should (eq (lookup-key ecef-page-mode-map [mouse-8]) #'ecef-back))
  (should (eq (lookup-key ecef-page-mode-map [mouse-9]) #'ecef-forward)))

(ert-deftest ecef-test-parity-external-scheme-xdg-open ()
  "Verify `ecef--open-external-scheme' prompts via `y-or-n-p' and runs `xdg-open'."
  (let ((prompted nil)
        (confirm-ans nil)
        (spawned nil))
    (cl-letf (((symbol-function 'y-or-n-p)
               (lambda (p) (setq prompted p) confirm-ans))
              ((symbol-function 'start-process)
               (lambda (&rest args) (setq spawned args) nil)))
      ;; Declined -> xdg-open NOT called
      (setq confirm-ans nil spawned nil prompted nil)
      (ecef--open-external-scheme "mailto:user@example.com?subject=Hi" "mailto")
      (should (equal prompted
                     "Open mailto link with system handler (mailto:user@example.com?subject=Hi)? "))
      (should-not spawned)
      ;; Confirmed -> xdg-open invoked asynchronously with direct argv
      (setq confirm-ans t spawned nil prompted nil)
      (ecef--open-external-scheme "mailto:user@example.com?subject=Hi" "mailto")
      (should (equal prompted
                     "Open mailto link with system handler (mailto:user@example.com?subject=Hi)? "))
      (should (equal spawned
                     '("ecef-xdg-open" nil "xdg-open"
                       "mailto:user@example.com?subject=Hi"))))))

(ert-deftest ecef-test-parity-cert-prompt-details ()
  "Verify `ecef--cert-prompt' formats error name, CN, issuer, expiry, and session-only."
  (with-temp-buffer
    (rename-buffer "*ecef: badcert*" t)
    (let ((p (ecef--cert-prompt
              (current-buffer)
              "https://127.0.0.1:8443/tls.html"
              "ERR_CERT_AUTHORITY_INVALID"
              '(:error_name "ERR_CERT_AUTHORITY_INVALID"
                :subject_cn "127.0.0.1"
                :issuer "127.0.0.1"
                :valid_to "2026-12-20"
                :self_signed t))))
      (should (string-match-p "ERR_CERT_AUTHORITY_INVALID" p))
      (should (string-match-p "CN=127.0.0.1" p))
      (should (string-match-p "Issuer=127.0.0.1" p))
      (should (string-match-p "Expires=2026-12-20" p))
      (should (string-match-p "self-signed" p))
      (should (string-match-p "this session only" p)))))

(ert-deftest ecef-test-parity-host-start-args-cuj-flags ()
  "Verify `ecef-remote-debugging-port' and `ecef-persist-session-cookies' CLI args."
  (let ((ecef-remote-debugging-port 9222)
        (ecef-persist-session-cookies t)
        (ecef-allow-no-sandbox nil)
        (ecef-enable-geolocation nil)
        (ecef-widevine-cdm-path nil)
        (ecef-host-log-file nil)
        (ecef-host-extra-env nil)
        (ecef-host-args nil))
    (cl-letf (((symbol-function 'ecef--ewm-p) (lambda () nil)))
      (let ((args (ecef--host-start-args)))
        (should (member "--remote-debugging-port=9222" args))
        (should (member "--persist-session-cookies" args))))))

(ert-deftest ecef-test-parity-console-and-devtools ()
  "Verify `*ecef-console*' formatting/cap and `ecef-devtools' IPC command."
  (when (get-buffer "*ecef-console*")
    (kill-buffer "*ecef-console*"))
  (unwind-protect
      (let ((ecef-console-max-lines 2)
            (sent nil))
        (with-temp-buffer
          (rename-buffer "*ecef: dev*" t)
          (setq ecef--id 12)
          (ecef--handle-console (current-buffer)
                                '(:level "warning" :message "first" :source "a.js" :line 1))
          (ecef--handle-console (current-buffer)
                                '(:level "error" :message "BOOM_42" :source "b.js" :line 7))
          (ecef--handle-console (current-buffer)
                                '(:level "info" :message "third" :source "c.js" :line 9))
          (with-current-buffer "*ecef-console*"
            (let ((txt (buffer-string)))
              (should-not (string-match-p "first" txt))
              (should (string-match-p "\\[ERROR\\] \\*ecef: dev\\* b\\.js:7: BOOM_42" txt))
              (should (string-match-p "\\[INFO\\] \\*ecef: dev\\* c\\.js:9: third" txt))))
          (cl-letf (((symbol-function 'ecef--send)
                     (lambda (vid type &optional plist _ser _flags)
                       (push (list vid type plist) sent))))
            (ecef-devtools)
            (should (equal sent (list (list 12 ecef--cmd-devtools '(:action "toggle"))))))))
    (when (get-buffer "*ecef-console*")
      (kill-buffer "*ecef-console*"))))

(ert-deftest ecef-test-parity-console-o1-line-count ()
  "S1: `ecef--handle-console' trims at `ecef-console-max-lines' without `line-number-at-pos'."
  (when (get-buffer "*ecef-console*")
    (kill-buffer "*ecef-console*"))
  (unwind-protect
      (let ((ecef-console-max-lines 3))
        (with-temp-buffer
          (rename-buffer "*ecef: o1*" t)
          (cl-letf (((symbol-function 'line-number-at-pos)
                     (lambda (&rest _args)
                       (error "line-number-at-pos must not be called"))))
            (ecef--handle-console (current-buffer)
                                  '(:level "info" :message "L1" :source "a.js" :line 1))
            (ecef--handle-console (current-buffer)
                                  '(:level "info" :message "L2\nL2b" :source "a.js" :line 2))
            (ecef--handle-console (current-buffer)
                                  '(:level "info" :message "L3" :source "a.js" :line 3))
            (with-current-buffer "*ecef-console*"
              (should (= ecef--console-line-count 3))
              (should-not (string-match-p "L1" (buffer-string)))
              (should (string-match-p "L2" (buffer-string)))
              (should (string-match-p "L2b" (buffer-string)))
              (should (string-match-p "L3" (buffer-string)))
              ;; Erasing the buffer resets the line counter on next append.
              (let ((inhibit-read-only t))
                (erase-buffer)))
            (ecef--handle-console (current-buffer)
                                  '(:level "info" :message "L4" :source "a.js" :line 4))
            (with-current-buffer "*ecef-console*"
              (should (= ecef--console-line-count 1))
              (should (string-match-p "L4" (buffer-string)))))))
    (when (get-buffer "*ecef-console*")
      (kill-buffer "*ecef-console*"))))

(provide 'test-ecef-parity)
;;; test-ecef-parity.el ends here
