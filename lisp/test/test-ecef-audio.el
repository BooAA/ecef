;;; test-ecef-audio.el --- ERT tests for per-tab audio mute and audible indicator -*- lexical-binding: t; -*-

;; Copyright (C) 2026 ecef contributors
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Hermetic Emacs --batch ERT tests for:
;; 1. `ecef-toggle-mute' sending `ECEF_CMD_SET_AUDIO_MUTED' and toggling `ecef--muted'.
;; 2. `ECEF_EVT_AUDIO_STATE' updating `ecef--audible' and `ecef--muted'.
;; 3. `ecef--mode-line' showing `[MUTE]' when muted and `[AUD]' when audible
;;    and not muted.
;; 4. Host restart recovery and top-level state transfer preserving mute state.

;;; Code:

(require 'ert)
(require 'cl-lib)

(defconst ecef-audio-test--dir
  (file-name-directory (or load-file-name buffer-file-name default-directory)))

(add-to-list 'load-path (expand-file-name ".." ecef-audio-test--dir))
(require 'ecef)

(ert-deftest ecef-test-audio-protocol-constants ()
  "Verify audio command and event IDs match `protocol/ecef_proto.h'."
  (should (= ecef--cmd-set-audio-muted 138))
  (should (= ecef--evt-audio-state 518)))

(ert-deftest ecef-test-audio-toggle-mute ()
  "Test `ecef-toggle-mute' sends command, toggles state, and updates mode-line."
  (let ((sent nil))
    (cl-letf (((symbol-function 'ecef--send)
               (lambda (vid type &optional plist _serial _flags)
                 (push (list vid type plist) sent))))
      (with-temp-buffer
        (ecef-mode)
        ;; Without a view ID, signals user-error.
        (should-error (ecef-toggle-mute) :type 'user-error)
        (should (null sent))

        (setq ecef--id 42
              ecef--url "https://meet.example.com/room")
        (should-not ecef--muted)
        (should-not (string-match-p (regexp-quote "[MUTE]") (ecef--mode-line)))

        ;; Mute
        (call-interactively #'ecef-toggle-mute)
        (should ecef--muted)
        (should (equal (car sent) (list 42 ecef--cmd-set-audio-muted '(:muted t))))
        (should (string-match-p (regexp-quote "[MUTE]") (ecef--mode-line)))

        ;; Unmute
        (call-interactively #'ecef-toggle-mute)
        (should-not ecef--muted)
        (should (equal (car sent) (list 42 ecef--cmd-set-audio-muted '(:muted :false))))
        (should-not (string-match-p (regexp-quote "[MUTE]") (ecef--mode-line)))))))

(ert-deftest ecef-test-audio-state-event-and-mode-line ()
  "Test `ECEF_EVT_AUDIO_STATE' updates buffer-local state and mode-line indicators."
  (let ((ecef--views (make-hash-table :test 'eql)))
    (with-temp-buffer
      (ecef-mode)
      (setq ecef--id 11
            ecef--url "https://video.example.com/watch")
      (puthash 11 (current-buffer) ecef--views)

      ;; Initially neither audible nor muted.
      (should-not (string-match-p (regexp-quote "[AUD]") (ecef--mode-line)))
      (should-not (string-match-p (regexp-quote "[MUTE]") (ecef--mode-line)))

      ;; Audible and unmuted -> [AUD] only.
      (ecef--dispatch ecef--evt-audio-state 11 0 '(:audible t :muted nil))
      (should ecef--audible)
      (should-not ecef--muted)
      (should (string-match-p (regexp-quote "[AUD]") (ecef--mode-line)))
      (should-not (string-match-p (regexp-quote "[MUTE]") (ecef--mode-line)))

      ;; Audible and muted -> [MUTE] takes precedence over [AUD].
      (ecef--dispatch ecef--evt-audio-state 11 0 '(:audible t :muted t))
      (should ecef--audible)
      (should ecef--muted)
      (should (string-match-p (regexp-quote "[MUTE]") (ecef--mode-line)))
      (should-not (string-match-p (regexp-quote "[AUD]") (ecef--mode-line)))

      ;; Not audible and muted -> [MUTE] still shown.
      (ecef--dispatch ecef--evt-audio-state 11 0 '(:audible nil :muted t))
      (should-not ecef--audible)
      (should ecef--muted)
      (should (string-match-p (regexp-quote "[MUTE]") (ecef--mode-line)))
      (should-not (string-match-p (regexp-quote "[AUD]") (ecef--mode-line)))

      ;; Silent and unmuted -> neither indicator shown.
      (ecef--dispatch ecef--evt-audio-state 11 0 '(:audible nil :muted nil))
      (should-not ecef--audible)
      (should-not ecef--muted)
      (should-not (string-match-p (regexp-quote "[AUD]") (ecef--mode-line)))
      (should-not (string-match-p (regexp-quote "[MUTE]") (ecef--mode-line))))))

(ert-deftest ecef-test-audio-recreate-and-transfer ()
  "Test host restart re-sends mute state and top-level transfer keeps audio state."
  (should (memq 'ecef--audible ecef--transferred-vars))
  (should (memq 'ecef--muted ecef--transferred-vars))
  (let ((ecef--views (make-hash-table :test 'eql))
        (sent nil))
    (with-temp-buffer
      (ecef-mode)
      (setq ecef--id 15
            ecef--url "https://meet.example.com/"
            ecef--audible t
            ecef--muted t)
      (puthash 15 (current-buffer) ecef--views)
      (cl-letf (((symbol-function 'ecef--send)
                 (lambda (vid type &optional plist _serial flags)
                   (push (list vid type plist flags) sent)))
                ((symbol-function 'ecef--apply-site-user-agent) #'ignore)
                ((symbol-function 'ecef--sync-user-scripts) #'ignore)
                ((symbol-function 'ecef--schedule-place) #'ignore))
        (ecef--recreate-views))
      (should-not ecef--audible)
      (should ecef--muted)
      (should (cl-some (lambda (ev)
                         (and (= (nth 0 ev) 15)
                              (= (nth 1 ev) ecef--cmd-set-audio-muted)
                              (equal (nth 2 ev) '(:muted t))))
                       sent)))))

(provide 'test-ecef-audio)
;;; test-ecef-audio.el ends here
