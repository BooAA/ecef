;;; test-ecef-pwayl.el --- ERT tests for pwayl / EWM support in ecef -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Unit tests for native Wayland (`pwayl') and PGTK Emacs support under
;; EWM: embed-mode auto-detection, pop-up menu policy (`ecef-popup-menus'),
;; pop-up positioning with HiDPI scale, EWM keyboard capture around
;; `x-popup-menu', and mode-line flushing on both `pgtk' and `pwayl' frames.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-pwayl-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-pwayl-test--dir))
(require 'ecef)

(defvar ewm-mode)
(defvar exwm--connection)

(ert-deftest ecef-test-pwayl-ewm-detection ()
  "Auto embed mode detects `pwayl' as EWM Wayland without `ewm-mode'."
  (let ((ecef-embed-mode 'auto)
        (ewm-mode nil)
        (exwm--connection nil))
    (cl-letf (((symbol-function 'window-system) (lambda (&optional _) 'pwayl))
              ((symbol-function 'getenv) (lambda (_) nil)))
      (should (ecef--ewm-p))
      (should (ecef--toplevel-p)))
    ;; Explicit reparent still overrides even on pwayl
    (let ((ecef-embed-mode 'reparent))
      (cl-letf (((symbol-function 'window-system) (lambda (&optional _) 'pwayl)))
        (should-not (ecef--ewm-p))
        (should-not (ecef--toplevel-p))))))

(ert-deftest ecef-test-pwayl-popup-policy ()
  "Pop-up menus are disabled on PGTK, opt-in (`always') on pwayl/EWM and oldXMenu."
  (cl-letf (((symbol-function 'display-popup-menus-p) (lambda (&optional _) t)))
    ;; PGTK: never use x-popup-menu, even when ecef-popup-menus is `always'.
    (let ((ecef-embed-mode 'ewm)
          (ecef-popup-menus 'always))
      (cl-letf (((symbol-function 'window-system) (lambda (&optional _) 'pgtk)))
        (should-not (ecef--use-popup-p))))

    ;; pwayl under EWM: nil by default (t), enabled when `always'.
    (let ((ecef-embed-mode 'ewm))
      (cl-letf (((symbol-function 'window-system) (lambda (&optional _) 'pwayl)))
        (let ((ecef-popup-menus nil))
          (should-not (ecef--use-popup-p)))
        (let ((ecef-popup-menus t))
          (should-not (ecef--use-popup-p)))
        (let ((ecef-popup-menus 'always))
          (should (ecef--use-popup-p)))))

    ;; No-toolkit X11: nil when `t', enabled when `always'.
    (let ((ecef-embed-mode 'reparent))
      (cl-letf (((symbol-function 'window-system) (lambda (&optional _) 'x))
                ((symbol-function 'featurep)
                 (lambda (feat &optional _sub) (not (eq feat 'x-toolkit)))))
        (let ((ecef-popup-menus t))
          (should-not (ecef--use-popup-p)))
        (let ((ecef-popup-menus 'always))
          (should (ecef--use-popup-p)))))))

(ert-deftest ecef-test-pwayl-popup-position-and-choose ()
  "`ecef--ui-choose' uses `x-popup-menu' with EWM capture on pwayl `always', minibuffer on PGTK."
  (let ((ecef-embed-mode 'ewm)
        (ecef-popup-menus 'always)
        (choices '(("One" . "1") ("Two" . "2")))
        (events nil)
        (got-pos nil))
    ;; pwayl + always -> x-popup-menu with EWM capture begin/end and scaled position
    (cl-letf (((symbol-function 'display-popup-menus-p) (lambda (&optional _) t))
              ((symbol-function 'window-system) (lambda (&optional _) 'pwayl))
              ((symbol-function 'get-buffer-window) (lambda (&rest _) (selected-window)))
              ((symbol-function 'window-inside-pixel-edges) (lambda (&optional _) '(10 20 810 620)))
              ((symbol-function 'frame-scale-factor) (lambda (&optional _) 2.0))
              ((symbol-function 'ewm-keyboard-capture-begin-module)
               (lambda (reason) (push (list 'begin reason) events) 'tok-pwayl))
              ((symbol-function 'ewm-keyboard-capture-end-module)
               (lambda (tok) (push (list 'end tok) events)))
              ((symbol-function 'x-popup-menu)
               (lambda (pos _menu) (setq got-pos pos) 1)))
      (should (equal (ecef--ui-choose "Select" choices "One" nil 100 50)
                     '("Two" . "2")))
      (should (equal (car got-pos) '(210 120)))
      (should (equal (nreverse events) '((begin "ecef-popup") (end tok-pwayl)))))

    ;; PGTK + always -> must use completing-read, never x-popup-menu
    (let ((popup-called nil))
      (cl-letf (((symbol-function 'display-popup-menus-p) (lambda (&optional _) t))
                ((symbol-function 'window-system) (lambda (&optional _) 'pgtk))
                ((symbol-function 'x-popup-menu)
                 (lambda (&rest _) (setq popup-called t) 0))
                ((symbol-function 'completing-read)
                 (lambda (&rest _) "One")))
        (should (equal (ecef--ui-choose "Select" choices "One" nil 100 50)
                       '("One" . "1")))
        (should-not popup-called)))))

(ert-deftest ecef-test-ewm-flush-mode-line-pgtk-and-pwayl ()
  "`ecef--ewm-flush-mode-line' coalesces redisplay on `pgtk' and `pwayl' frames."
  (let ((ecef-embed-mode 'ewm)
        (inhibit-redisplay nil)
        (ecef--ewm-redisplay-frames nil)
        (ecef--ewm-redisplay-timer nil))
    (dolist (ws '(pgtk pwayl))
      (let ((flushed 0))
        (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) (selected-window)))
                  ((symbol-function 'frame-live-p) (lambda (_) ws))
                  ((symbol-function 'redisplay) (lambda (&optional _) (setq flushed (1+ flushed)))))
          (dotimes (_ 5)
            (ecef--ewm-flush-mode-line (current-buffer)))
          (should (= flushed 0))
          (sleep-for 0.02)
          (should (= flushed 1)))))
    ;; Non-Wayland (e.g. x) does not call redisplay via EWM flusher
    (let ((flushed 0))
      (cl-letf (((symbol-function 'get-buffer-window) (lambda (&rest _) (selected-window)))
                ((symbol-function 'frame-live-p) (lambda (_) 'x))
                ((symbol-function 'redisplay) (lambda (&optional _) (setq flushed (1+ flushed)))))
        (ecef--ewm-flush-mode-line (current-buffer))
        (sleep-for 0.02)
        (should (= flushed 0))))))

(provide 'test-ecef-pwayl)
;;; test-ecef-pwayl.el ends here
