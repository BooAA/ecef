;;; test-ecef-hints-click.el --- ERT tests for trusted hint click dispatch -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic Emacs --batch ERT tests for `ecef-hints' trusted click IPC
;; (`ecef--cmd-click').

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-hints-click-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-hints-click-test--dir))
(require 'ecef)
(require 'ecef-hints)

(ert-deftest ecef-test-hints-click-sends-cmd-click ()
  "Hint click result dispatches `ecef--cmd-click' without entering insert mode."
  (let ((sent nil)
        (inserted nil)
        (ecef-hints--state nil))
    (with-temp-buffer
      (setq-local ecef--id 42)
      (cl-letf (((symbol-function 'ecef--send)
                 (lambda (vid type &optional plist _serial _flags)
                   (push (list vid type plist) sent)))
                ((symbol-function 'ecef-insert-mode)
                 (lambda () (setq inserted t))))
        (setq ecef-hints--state
              (list :buffer (current-buffer) :id 42 :mode 'click
                    :typed "a" :session 7 :map (make-sparse-keymap) :exit nil))
        (ecef-hints--callback (list :n 0 :done "click" :x 123.5 :y 45.25 :s 7) nil)
        (should-not ecef-hints--state)
        (should-not inserted)
        (should (equal sent (list (list 42 ecef--cmd-click (list :x 123.5 :y 45.25)))))))))

(ert-deftest ecef-test-hints-aria-input-clicks-and-enters-insert ()
  "Hint ARIA input with coords sends `ecef--cmd-click' and enters insert mode."
  (let ((sent nil)
        (inserted nil)
        (ecef-hints--state nil))
    (with-temp-buffer
      (setq-local ecef--id 9)
      (cl-letf (((symbol-function 'ecef--send)
                 (lambda (vid type &optional plist _serial _flags)
                   (push (list vid type plist) sent)))
                ((symbol-function 'window-buffer)
                 (lambda (&optional _w) (current-buffer)))
                ((symbol-function 'ecef-insert-mode)
                 (lambda () (setq inserted t))))
        (setq ecef-hints--state
              (list :buffer (current-buffer) :id 9 :mode 'click
                    :typed "b" :session 3 :map (make-sparse-keymap) :exit nil))
        (ecef-hints--callback (list :n 0 :done "input" :x 10 :y 20 :s 3) nil)
        (should-not ecef-hints--state)
        (should inserted)
        (should (equal sent (list (list 9 ecef--cmd-click (list :x 10.0 :y 20.0)))))))))

(ert-deftest ecef-test-hints-editable-input-skips-click ()
  "Editable input result without coords enters insert mode without clicking."
  (let ((sent nil)
        (inserted nil)
        (ecef-hints--state nil))
    (with-temp-buffer
      (setq-local ecef--id 11)
      (cl-letf (((symbol-function 'ecef--send)
                 (lambda (vid type &optional plist _serial _flags)
                   (push (list vid type plist) sent)))
                ((symbol-function 'window-buffer)
                 (lambda (&optional _w) (current-buffer)))
                ((symbol-function 'ecef-insert-mode)
                 (lambda () (setq inserted t))))
        (setq ecef-hints--state
              (list :buffer (current-buffer) :id 11 :mode 'click
                    :typed "c" :session 4 :map (make-sparse-keymap) :exit nil))
        (ecef-hints--callback (list :n 0 :done "input" :s 4) nil)
        (should inserted)
        (should-not sent)))))

(ert-deftest ecef-test-hints-click-without-coords-is-safe ()
  "Hint click result without coords does not send `ecef--cmd-click'."
  (let ((sent nil)
        (ecef-hints--state nil))
    (with-temp-buffer
      (setq-local ecef--id 12)
      (cl-letf (((symbol-function 'ecef--send)
                 (lambda (vid type &optional plist _serial _flags)
                   (push (list vid type plist) sent))))
        (setq ecef-hints--state
              (list :buffer (current-buffer) :id 12 :mode 'click
                    :typed "d" :session 5 :map (make-sparse-keymap) :exit nil))
        (ecef-hints--callback (list :n 0 :done "click" :s 5) nil)
        (should-not ecef-hints--state)
        (should-not sent)))))

(provide 'test-ecef-hints-click)
;;; test-ecef-hints-click.el ends here
