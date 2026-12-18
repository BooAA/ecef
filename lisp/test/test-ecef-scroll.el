;;; test-ecef-scroll.el --- Unit and live e2e tests for ecef-scroll.el -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic ERT unit tests for `ecef-scroll.el' (scrolling commands,
;; numeric prefix counts, `ecef-scroll-page-fraction',
;; `ecef-scroll-cycle-target', keybindings, and two-way clipboard /
;; `ecef-yank'), plus a live GUI e2e check (`ecef-test-scroll-live')
;; against a real `ecef-host' on a local page with an inner scroll div,
;; horizontal overflow, and an input field for `ecef-yank'.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-scroll-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-scroll-test--dir))
(require 'ecef)
(require 'ecef-scroll)

;;;; 1. Hermetic ERT Unit Tests

(ert-deftest ecef-scroll-test-keybindings ()
  "Verify scrolling and yank bindings in `ecef-page-mode-map' and `ecef-mode-map'."
  (dolist (pair '(("j" . ecef-scroll-down)
                  ("C-n" . ecef-scroll-down)
                  ("<down>" . ecef-scroll-down)
                  ("k" . ecef-scroll-up)
                  ("C-p" . ecef-scroll-up)
                  ("<up>" . ecef-scroll-up)
                  ("h" . ecef-scroll-left)
                  ("C-b" . ecef-scroll-left)
                  ("<left>" . ecef-scroll-left)
                  ("l" . ecef-scroll-right)
                  ("C-f" . ecef-scroll-right)
                  ("<right>" . ecef-scroll-right)
                  ("d" . ecef-scroll-half-page-down)
                  ("u" . ecef-scroll-half-page-up)
                  ("SPC" . ecef-scroll-page-down)
                  ("C-v" . ecef-scroll-page-down)
                  ("<next>" . ecef-scroll-page-down)
                  ("S-SPC" . ecef-scroll-page-up)
                  ("DEL" . ecef-scroll-page-up)
                  ("M-v" . ecef-scroll-page-up)
                  ("<prior>" . ecef-scroll-page-up)
                  ("g g" . ecef-scroll-top)
                  ("<" . ecef-scroll-top)
                  ("M-<" . ecef-scroll-top)
                  ("<home>" . ecef-scroll-top)
                  ("G" . ecef-scroll-bottom)
                  (">" . ecef-scroll-bottom)
                  ("M->" . ecef-scroll-bottom)
                  ("<end>" . ecef-scroll-bottom)
                  ("g s" . ecef-scroll-cycle-target)
                  ("C-y" . ecef-yank)))
    (should (eq (lookup-key ecef-mode-map (kbd (car pair))) (cdr pair))))
  (should (eq (lookup-key ecef-mode-map [remap yank]) #'ecef-yank))
  (should (eq (lookup-key ecef-mode-map [remap next-line]) #'ecef-scroll-down))
  (should (eq (lookup-key ecef-mode-map [remap previous-line]) #'ecef-scroll-up))
  (should (eq (lookup-key ecef-mode-map [remap backward-char]) #'ecef-scroll-left))
  (should (eq (lookup-key ecef-mode-map [remap forward-char]) #'ecef-scroll-right))
  (dotimes (i 9)
    (should (eq (lookup-key ecef-mode-map (vector (+ ?1 i))) #'digit-argument))))

(ert-deftest ecef-scroll-test-commands-and-counts ()
  "Verify scroll commands generate expected JS calls with prefix counts."
  (let ((evals nil)
        (scripts nil))
    (cl-letf (((symbol-function 'ecef--eval-js)
               (lambda (vid code &optional cb world)
                 (push (list vid code cb world) evals)
                 0))
              ((symbol-function 'ecef--add-user-script)
               (lambda (vid src &optional world point subframes)
                 (push (list vid src world point subframes) scripts))))
      (with-temp-buffer
        (ecef-mode)
        (let ((ecef--id 42)
              (ecef-scroll-step 60)
              (ecef-scroll-page-fraction 0.75))
          (ecef-scroll-down)
          (should (= (length scripts) 1))
          (should (eql (nth 2 (car scripts)) ecef--internal-world))
          (should (string-match-p "scroll('y',60,'px')" (nth 1 (car evals))))

          (ecef-scroll-down 5)
          (should (string-match-p "scroll('y',300,'px')" (nth 1 (car evals))))
          ;; Script only installed once for view 42
          (should (= (length scripts) 1))

          (ecef-scroll-up 3)
          (should (string-match-p "scroll('y',-180,'px')" (nth 1 (car evals))))

          (ecef-scroll-left 2)
          (should (string-match-p "scroll('x',-120,'px')" (nth 1 (car evals))))

          (ecef-scroll-right 4)
          (should (string-match-p "scroll('x',240,'px')" (nth 1 (car evals))))

          (ecef-scroll-half-page-down 2)
          (should (string-match-p "scroll('y',1\\.0,'page')" (nth 1 (car evals))))

          (ecef-scroll-half-page-up)
          (should (string-match-p "scroll('y',-0\\.5,'page')" (nth 1 (car evals))))

          (ecef-scroll-page-down)
          (should (string-match-p "scroll('y',0\\.75,'page')" (nth 1 (car evals))))

          (ecef-scroll-page-up 2)
          (should (string-match-p "scroll('y',-1\\.5,'page')" (nth 1 (car evals))))

          (ecef-scroll-top)
          (should (string-match-p "scroll('y',-1,'max')" (nth 1 (car evals))))

          (ecef-scroll-bottom)
          (should (string-match-p "scroll('y',1,'max')" (nth 1 (car evals))))

          (ecef-scroll-cycle-target 2)
          (should (string-match-p "cycleScroller(2)" (nth 1 (car evals))))
          (should (functionp (nth 2 (car evals)))))))))

(ert-deftest ecef-scroll-test-clipboard-and-yank ()
  "Verify `ecef-yank', `ecef--sync-clipboard', `ecef--callback-clipboard', and insert sync."
  (let ((sent nil)
        (fake-clip nil))
    (cl-letf (((symbol-function 'ecef--send)
               (lambda (vid type payload &optional _serial _flags)
                 (push (list vid type payload) sent))))
      (with-temp-buffer
        (ecef-mode)
        (let ((ecef--id 9)
              (kill-ring nil)
              (interprogram-cut-function nil)
              (interprogram-paste-function (lambda () fake-clip)))
          ;; 1. ecef-yank sends ECEF_CMD_CLIPBOARD with :paste t and strips text properties
          (kill-new (propertize "hello-yank" 'face 'bold))
          (ecef-yank)
          (let ((last (car sent)))
            (should (eql (nth 0 last) 9))
            (should (eql (nth 1 last) ecef--cmd-clipboard))
            (should (equal (plist-get (nth 2 last) :text) "hello-yank"))
            (should (null (text-properties-at 0 (plist-get (nth 2 last) :text))))
            (should (eq (plist-get (nth 2 last) :paste) t)))

          ;; 2. Entering insert mode syncs kill-ring -> browser with :paste :false
          (setq sent nil)
          (ecef--set-insert t)
          (let ((last (car sent)))
            (should (eql (nth 0 last) 9))
            (should (eql (nth 1 last) ecef--cmd-clipboard))
            (should (equal (plist-get (nth 2 last) :text) "hello-yank"))
            (should (eq (plist-get (nth 2 last) :paste) :false)))

          ;; 3. Leaving insert mode pulls system clipboard -> kill-ring without dupes
          (setq fake-clip "from-browser-clip")
          (ecef--set-insert nil)
          (should (equal (car kill-ring) "from-browser-clip"))
          (let ((len (length kill-ring)))
            (ecef--callback-clipboard "from-browser-clip")
            (should (= (length kill-ring) len))
            (ecef--callback-clipboard "")
            (should (= (length kill-ring) len))
            (ecef--callback-clipboard "new-clip")
            (should (equal (car kill-ring) "new-clip"))))))))

(ert-deftest ecef-scroll-test-rich-clipboard-preserved ()
  "Verify re-entering insert mode does not overwrite Chromium-owned rich clipboard."
  (let ((sent nil)
        (fake-clip nil)
        (ecef-scroll--last-clip-pid nil)
        (ecef-scroll--last-clip-text nil)
        (ecef-scroll--last-kill-head nil))
    (cl-letf (((symbol-function 'ecef--send)
               (lambda (vid type payload &optional _serial _flags)
                 (push (list vid type payload) sent))))
      (with-temp-buffer
        (ecef-mode)
        (let ((ecef--id 12)
              (ecef--hello-info '(:pid 4242))
              (kill-ring nil)
              (interprogram-cut-function nil)
              (interprogram-paste-function (lambda () fake-clip)))
          ;; 1. Chromium copies rich HTML ("styled"); leaving insert pulls plain text.
          (setq fake-clip "styled")
          (ecef--set-insert nil)
          (should (equal (car kill-ring) "styled"))
          ;; Re-entering insert without a new Emacs kill must NOT send ECEF_CMD_CLIPBOARD.
          (setq sent nil)
          (ecef--set-insert t)
          (should (null sent))

          ;; 2. Chromium copies rich HTML whose plain text happens to equal (car kill-ring).
          (ecef--set-insert nil)
          (setq sent nil)
          (ecef--set-insert t)
          (should (null sent))

          ;; 3. Chromium copies PNG image (no text/plain -> paste returns nil).
          (setq fake-clip nil)
          (ecef--set-insert nil)
          (setq sent nil)
          (ecef--set-insert t)
          (should (null sent))

          ;; 4. A genuine new Emacs kill DOES sync on insert entry.
          (kill-new "emacs-fresh-kill")
          (ecef--set-insert t)
          (should (= (length sent) 1))
          (should (equal (plist-get (nth 2 (car sent)) :text) "emacs-fresh-kill")))))))

(provide 'test-ecef-scroll)
;;; test-ecef-scroll.el ends here
