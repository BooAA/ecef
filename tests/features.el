;;; features.el --- Caret/visual, find-in-page, clipboard, and download E2E tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

(require 'ecef-test-lib)
(require 'ecef-caret)
(require 'ecef-scroll)
(declare-function ecef-module-stats "ecef-module" ())

(defvar ecef-test-feat-dir
  (file-name-as-directory (expand-file-name "features" ecef-test-out-dir)))
(make-directory ecef-test-feat-dir t)

(defconst ecef-test-feat-dl-body "ecef-download-payload-0123456789\n")

(with-temp-file (expand-file-name "sample.txt" ecef-test-feat-dir)
  (insert ecef-test-feat-dl-body))

(with-temp-file (expand-file-name "page2.html" ecef-test-feat-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Features Page 2</title></head><body><p id='p3'>navigated caret target</p><button id='fs-btn' onclick='document.getElementById(\"fs-btn\").requestFullscreen()'>Fullscreen</button></body></html>"))

(with-temp-file (expand-file-name "bg-timer.html" ecef-test-feat-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>BG Timer Test</title></head>"
          "<body><p id='status'>ready</p><script>"
          "window.__freezeCount = 0;"
          "document.addEventListener('freeze', () => { window.__freezeCount++; });"
          "window.__timerFired = false;"
          "window.__timerElapsed = -1;"
          "window.__notifPerm = 'pending';"
          "window.requestNotifPerm = function() {"
          "  window.__notifPerm = 'pending';"
          "  Notification.requestPermission().then(p => { window.__notifPerm = p; }, e => { window.__notifPerm = 'err:' + e.name; });"
          "};"
          "window.armTimer = function(ms, tag) {"
          "  window.__timerFired = false;"
          "  window.__timerElapsed = -1;"
          "  const t0 = performance.now();"
          "  setTimeout(() => {"
          "    window.__timerElapsed = Math.round(performance.now() - t0);"
          "    window.__timerFired = true;"
          "    if (tag && Notification.permission === 'granted') {"
          "      new Notification('BG Timer', { body: 'Fired while hidden', tag: tag });"
          "    }"
          "  }, ms);"
          "};"
          "</script></body></html>"))

(with-temp-file (expand-file-name "index.html" ecef-test-feat-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>Features Test</title>
<style>
body { font: 16px/1.5 sans-serif; margin: 16px; }
p { margin: 8px 0; }
</style></head>
<body>
<p id='p1'>alpha bravo charlie delta</p>
<p id='p2'>echo foxtrot golf hotel</p>
<p id='find-p'>needle one, needle two, NEEDLE three, needle four.</p>
<p><span id='clip-src'>ECEF-CLIP-FROM-PAGE</span></p>
<p><input id='clip-in' type='text' value='' style='width:240px;height:28px'></p>
<p><textarea id='clip-ta' rows='3' cols='32'></textarea></p>
<p><a id='dl-link' href='/sample.txt' download='sample.txt'>Download Sample</a></p>
</body></html>"))

(defvar ecef-test--dl-mode 'accept)
(defvar ecef-test--dl-dest nil)
(defvar ecef-test--dl-strip-accept-path nil)
(defvar ecef-test--dl-on-prompt nil)

(advice-add 'read-file-name :override
            (lambda (_prompt &optional _dir _default _mustmatch _initial _pred)
              (when (functionp ecef-test--dl-on-prompt)
                (funcall ecef-test--dl-on-prompt))
              (if (eq ecef-test--dl-mode 'cancel)
                  (signal 'quit nil)
                ecef-test--dl-dest)))

(advice-add 'ecef--download-action :around
            (lambda (orig view-id dl-id action &optional path)
              (if (and ecef-test--dl-strip-accept-path (equal action "accept"))
                  (funcall orig view-id dl-id action nil)
                (funcall orig view-id dl-id action path))))

(defun ecef-test--file-contents (path)
  "Return the raw contents of PATH as a string, or nil if missing."
  (when (file-exists-p path)
    (with-temp-buffer
      (insert-file-contents-literally path)
      (buffer-string))))

(defun ecef-test--tree-cpu-pct (root-pid duration)
  "Measure total CPU percentage of ROOT-PID and its descendants over DURATION s."
  (let* ((py (concat
              "import os, sys, time\n"
              "root = int(sys.argv[1]); dur = float(sys.argv[2])\n"
              "clk = os.sysconf(os.sysconf_names['SC_CLK_TCK'])\n"
              "def tree(p):\n"
              "    seen, st = set(), [p]\n"
              "    while st:\n"
              "        cur = st.pop()\n"
              "        if cur in seen or not os.path.exists(f'/proc/{cur}/stat'): continue\n"
              "        seen.add(cur)\n"
              "        try:\n"
              "            for tid in os.listdir(f'/proc/{cur}/task'):\n"
              "                try:\n"
              "                    for tok in open(f'/proc/{cur}/task/{tid}/children').read().split():\n"
              "                        st.append(int(tok))\n"
              "                except OSError: pass\n"
              "        except OSError: pass\n"
              "    return seen\n"
              "def ticks(pids):\n"
              "    tot = 0\n"
              "    for p in pids:\n"
              "        try:\n"
              "            s = open(f'/proc/{p}/stat').read()\n"
              "            f = s[s.rfind(')')+2:].split()\n"
              "            tot += int(f[11]) + int(f[12])\n"
              "        except OSError: pass\n"
              "    return tot\n"
              "p0 = tree(root); c0 = ticks(p0); t0 = time.monotonic()\n"
              "time.sleep(dur)\n"
              "p1 = p0 | tree(root); c1 = ticks(p1); dt = max(0.01, time.monotonic() - t0)\n"
              "print(f'{100.0 * max(0, c1 - c0) / (clk * dt):.2f}')\n"))
         (out (string-trim (ecef-test-call "python3" "-c" py
                                          (number-to-string root-pid)
                                          (format "%.2f" duration)))))
    (if (string-match-p "^[0-9]+\\(\\.[0-9]+\\)?$" out)
        (string-to-number out)
      999.0)))

(defun ecef-test--x-focus-in-p (vxid)
  "Return non-nil if current X11 focus is VXID or a descendant window of VXID."
  (let ((xf (ecef-test-x-focus)))
    (and (integerp xf) (integerp vxid) (> xf 0)
         (or (eql xf vxid)
             (and (string-match-p
                   (format "\\b0x%x\\b" xf)
                   (ecef-test-call "xwininfo" "-tree" "-id" (format "0x%x" vxid)))
                  t)))))

(ecef-test-deftest
  (let* ((srv (ecef-test-http-start ecef-test-feat-dir))
         (url (format "http://127.0.0.1:%d/index.html" (cdr srv)))
         (buf (ecef-test-open url 25))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))

    (ecef-test-await-geom xid (selected-window) 8)
    (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid)))
    (ecef-test-sleep 0.2)

    ;;;; 1. Caret / Visual / Visual-Line selection + Yank

    ;; 1a. Lazy injection: __ecefCaret not injected before first invocation
    (let ((before (ecef-test-js vid "typeof window.__ecefCaret" 1)))
      (ecef-test-report "caret-not-eagerly-injected" (equal before "undefined")
                       (format "typeof=%S" before)))

    ;; 1b. Enter caret mode via 'v', visual select line via transient keymap (v $ o y)
    (ecef-test-js vid "window.getSelection().collapse(document.getElementById('p1').firstChild, 0); 1" 1)
    (ecef-test-xdotool "key" "v")
    (let ((started (ecef-test-await
                    (and ecef-caret--state
                         (not (plist-get ecef-caret--state :starting))
                         (equal (buffer-local-value 'ecef--caret-lighter buf) " [caret]")
                         (eql (ecef-test-js vid "document.querySelectorAll('[data-ecef-caret]').length" 1) 1))
                    6)))
      (ecef-test-report "caret-start-and-overlay" (not (null started))
                       (format "lighter=%S" (buffer-local-value 'ecef--caret-lighter buf))))

    (kill-new "sentinel-before-visual")
    (ecef-test-xdotool "key" "v")
    (let ((vis-lighter (ecef-test-await
                        (and (equal (buffer-local-value 'ecef--caret-lighter buf) " [visual]")
                             (buffer-local-value 'ecef--caret-lighter buf))
                        6)))
      (ecef-test-report "caret-visual-lighter" (equal vis-lighter " [visual]")
                       (format "lighter=%S" vis-lighter)))
    (ecef-test-xdotool "key" "dollar" "o" "y")
    (let ((yanked (ecef-test-await
                   (let ((k (current-kill 0 t)))
                     (and (not (equal k "sentinel-before-visual")) k))
                   6))
          (ov-after (ecef-test-js vid "document.querySelectorAll('[data-ecef-caret]').length" 1)))
      (ecef-test-report "caret-visual-yank"
                       (and (equal yanked "alpha bravo charlie delta")
                            (null ecef-caret--state)
                            (null (buffer-local-value 'ecef--caret-lighter buf))
                            (eql ov-after 0))
                       (format "yanked=%S state=%S ov=%S" yanked ecef-caret--state ov-after)))

    ;; 1c. Visual-line selection across two paragraphs + yank
    (with-current-buffer buf
      (ecef-caret-mode))
    (ecef-test-await (and ecef-caret--state (not (plist-get ecef-caret--state :starting))) 6)
    (ecef-test-js vid "window.getSelection().collapse(document.getElementById('p1').firstChild, 6); 1" 1)
    (kill-new "sentinel-before-line")
    (with-current-buffer buf
      (ecef-caret-toggle-line))
    (let ((line-lighter (buffer-local-value 'ecef--caret-lighter buf)))
      (ecef-test-report "caret-line-lighter" (equal line-lighter " [visual-line]")
                       (format "lighter=%S" line-lighter)))
    (with-current-buffer buf
      (ecef-caret-down)
      (ecef-caret-yank))
    (let ((yanked (ecef-test-await
                   (let ((k (current-kill 0 t)))
                     (and (not (equal k "sentinel-before-line")) k))
                   6)))
      (ecef-test-report "caret-visual-line-yank"
                       (and (stringp yanked)
                            (string-match-p "alpha bravo charlie delta" yanked)
                            (string-match-p "echo foxtrot golf hotel" yanked))
                       (format "yanked=%S" yanked)))

    ;; 1d. Caret exit cleans up state and overlay
    (with-current-buffer buf
      (ecef-caret-mode))
    (ecef-test-await (and ecef-caret--state (not (plist-get ecef-caret--state :starting))) 6)
    (with-current-buffer buf
      (ecef-caret-exit))
    (let ((cleared (ecef-test-await
                    (and (null ecef-caret--state)
                         (eql (ecef-test-js vid "document.querySelectorAll('[data-ecef-caret]').length" 1) 0))
                    6)))
      (ecef-test-report "caret-exit-clears" (not (null cleared))
                       (format "state=%S" ecef-caret--state)))

    ;;;; 2. Incremental Find-in-Page (ecef-isearch, next, prev, smart-case, clear)

    (ecef-test-xdotool "windowfocus" "--sync" (number-to-string (ecef-test-frame-outer-xid)))
    (ecef-test-sleep 0.15)
    (let ((t0 (float-time)))
      (ecef-test-xdotool "key" "slash")
      (ecef-test-await (and ecef--isearch-id (active-minibuffer-window)) 6)
      (ecef-test-xdotool "type" "--delay" "30" "needle")
      (let* ((ev (ecef-test-await
                  (ecef-test-find-event ecef--evt-find-result t0 vid
                                       (lambda (d)
                                         (and (eql (plist-get d :matches) 4)
                                              (eql (plist-get d :active) 1))))
                  6))
             (ov-str (and (overlayp ecef--isearch-overlay)
                          (overlay-get ecef--isearch-overlay 'after-string))))
        (ecef-test-report "isearch-matches-and-overlay"
                         (and ev (equal ov-str " [1/4]"))
                         (format "ev=%S ov=%S" (nth 4 ev) ov-str)))

      ;; Repeat forward (C-s) -> 2/4
      (let ((t1 (float-time)))
        (ecef-test-xdotool "key" "ctrl+s")
        (let ((ev (ecef-test-await
                   (ecef-test-find-event ecef--evt-find-result t1 vid
                                        (lambda (d)
                                          (and (eql (plist-get d :matches) 4)
                                               (eql (plist-get d :active) 2))))
                   6)))
          (ecef-test-report "isearch-repeat-forward" (not (null ev))
                           (format "ev=%S" (nth 4 ev)))))

      ;; Repeat backward (C-r) -> 1/4
      (let ((t2 (float-time)))
        (ecef-test-xdotool "key" "ctrl+r")
        (let ((ev (ecef-test-await
                   (ecef-test-find-event ecef--evt-find-result t2 vid
                                        (lambda (d)
                                          (and (eql (plist-get d :matches) 4)
                                               (eql (plist-get d :active) 1))))
                   6)))
          (ecef-test-report "isearch-repeat-backward" (not (null ev))
                           (format "ev=%S" (nth 4 ev)))))

      ;; Accept with RET -> minibuffer closes, last query recorded
      (ecef-test-xdotool "key" "Return")
      (ecef-test-await (null (active-minibuffer-window)) 6)
      (ecef-test-report "isearch-accept-ret"
                       (and (null ecef--isearch-id)
                            (equal ecef-search-last-query "needle")
                            (equal (buffer-local-value 'ecef--find-query buf) "needle"))
                       (format "last=%S buf-q=%S"
                               ecef-search-last-query
                               (buffer-local-value 'ecef--find-query buf))))

    ;; Outside minibuffer: ecef-search-next (n) and ecef-search-previous (N)
    (let ((t3 (float-time)))
      (with-current-buffer buf (ecef-search-next))
      (let ((ev (ecef-test-await
                 (ecef-test-find-event ecef--evt-find-result t3 vid
                                      (lambda (d)
                                        (and (eql (plist-get d :matches) 4)
                                             (eql (plist-get d :active) 2))))
                 6)))
        (ecef-test-report "find-search-next" (not (null ev)) (format "ev=%S" (nth 4 ev)))))
    (let ((t4 (float-time)))
      (with-current-buffer buf (ecef-search-previous))
      (let ((ev (ecef-test-await
                 (ecef-test-find-event ecef--evt-find-result t4 vid
                                      (lambda (d)
                                        (and (eql (plist-get d :matches) 4)
                                             (eql (plist-get d :active) 1))))
                 6)))
        (ecef-test-report "find-search-previous" (not (null ev)) (format "ev=%S" (nth 4 ev)))))

    ;; Smart-case: uppercase query matches only "NEEDLE" (1 match)
    (let ((t5 (float-time)))
      (with-current-buffer buf (ecef--find-send vid "NEEDLE" nil))
      (let ((ev (ecef-test-await
                 (ecef-test-find-event ecef--evt-find-result t5 vid
                                      (lambda (d)
                                        (and (eql (plist-get d :matches) 1)
                                             (eql (plist-get d :active) 1))))
                 6)))
        (ecef-test-report "find-smart-case" (not (null ev)) (format "ev=%S" (nth 4 ev)))))

    ;; Clear search via C-g in isearch
    (let ((t6 (float-time)))
      (ecef-test-xdotool "key" "slash")
      (ecef-test-await (and ecef--isearch-id (active-minibuffer-window)) 6)
      (ecef-test-xdotool "key" "ctrl+g")
      (ecef-test-await (null (active-minibuffer-window)) 6)
      (let ((ev (ecef-test-await
                 (ecef-test-find-event ecef--evt-find-result t6 vid
                                      (lambda (d)
                                        (and (eql (plist-get d :matches) 0)
                                             (eql (plist-get d :active) 0))))
                 6)))
        (ecef-test-report "isearch-clear-on-quit"
                         (and ev (null (buffer-local-value 'ecef--find-query buf)))
                         (format "ev=%S q=%S" (nth 4 ev)
                                 (buffer-local-value 'ecef--find-query buf)))))

    ;;;; 3. Two-Way Clipboard (page -> kill-ring, Emacs -> page paste)

    ;; 3a. Page selection -> Emacs kill-ring via ecef-copy-selection
    (kill-new "sentinel-before-copy")
    (ecef-test-js vid "(function(){
      var el = document.getElementById('clip-src');
      var r = document.createRange();
      r.selectNodeContents(el);
      var s = window.getSelection();
      s.removeAllRanges();
      s.addRange(r);
      return s.toString();
    })()" 0)
    (with-current-buffer buf (ecef-copy-selection))
    (let ((copied (ecef-test-await
                   (let ((k (current-kill 0 t)))
                     (and (not (equal k "sentinel-before-copy")) k))
                   6)))
      (ecef-test-report "clipboard-copy-selection"
                       (equal copied "ECEF-CLIP-FROM-PAGE")
                       (format "copied=%S" copied)))

    ;; 3b. Emacs -> Page paste via ECEF_CMD_CLIPBOARD
    (ecef-test-js vid "(function(){
      var inp = document.getElementById('clip-in');
      inp.value = '';
      inp.focus();
      return document.activeElement === inp;
    })()" 0)
    (with-current-buffer buf
      (ecef--set-buffer-focus buf t))
    (ecef-test-sleep 0.15)
    (ecef--send vid ecef--cmd-clipboard (list :text "ECEF-CLIP-FROM-EMACS" :paste t))
    (let ((pasted (ecef-test-await
                   (let ((v (ecef-test-js vid "document.getElementById('clip-in').value" 0)))
                     (and (stringp v) (not (string-empty-p v)) v))
                   6)))
      (ecef-test-report "clipboard-paste-to-page"
                       (equal pasted "ECEF-CLIP-FROM-EMACS")
                       (format "pasted=%S" pasted)))
    (with-current-buffer buf
      (ecef--set-buffer-focus buf nil))
    (ecef-test-sleep 0.1)

    ;; 3b2. ecef-yank into plain <input type="text"> (no JS paste handler,
    ;; remote debugging disabled) and single-step Ctrl+Z undo
    (ecef-test-js vid "(function(){
      var inp = document.getElementById('clip-in');
      inp.value = '';
      inp.focus();
      return document.activeElement === inp;
    })()" 0)
    (with-current-buffer buf
      (ecef--set-buffer-focus buf t))
    (ecef-test-await (and (buffer-local-value 'ecef--insert buf)
                          (or (not (eq window-system 'x))
                              (ecef-test--x-focus-in-p xid)))
                     5)
    (ecef-test-sleep 0.1)
    (kill-new "YANK_PLAIN_UNDO")
    (with-current-buffer buf (ecef-yank vid))
    (let* ((rdp-off (null ecef-remote-debugging-port))
           (yanked (ecef-test-await
                    (let ((v (ecef-test-js vid "document.getElementById('clip-in').value" 0)))
                      (and (equal v "YANK_PLAIN_UNDO") v))
                    5)))
      (when (and yanked (eq window-system 'x))
        (ecef-test-xdotool "key" "ctrl+z"))
      (let ((after-undo
             (if (and yanked (eq window-system 'x))
                 (ecef-test-await
                  (let ((v (ecef-test-js vid "document.getElementById('clip-in').value" 0)))
                    (and (equal v "") v))
                  5)
               "")))
        (ecef-test-report "clipboard-yank-plain-input-undo"
                         (and rdp-off
                              (equal yanked "YANK_PLAIN_UNDO")
                              (equal after-undo ""))
                         (format "rdp-off=%S yanked=%S after-undo=%S"
                                 rdp-off yanked after-undo))))
    (with-current-buffer buf
      (ecef--set-buffer-focus buf nil))
    (ecef-test-sleep 0.1)

    ;; 3c. P1 <textarea> M-w (ecef-copy-selection) when window.getSelection() is empty
    (kill-new "sentinel-before-textarea-copy")
    (ecef-test-js vid "(function(){
      var s = window.getSelection();
      if (s) s.removeAllRanges();
      var ta = document.getElementById('clip-ta');
      ta.value = 'TEXTAREA_COPY_OK';
      ta.focus();
      ta.select();
      return document.activeElement === ta
        && ta.value.slice(ta.selectionStart, ta.selectionEnd) === 'TEXTAREA_COPY_OK';
    })()" 0)
    (with-current-buffer buf (ecef-copy-selection))
    (let ((ta-copied (ecef-test-await
                      (let ((k (car kill-ring)))
                        (and (stringp k)
                             (not (equal k "sentinel-before-textarea-copy"))
                             k))
                      6)))
      (ecef-test-report "clipboard-textarea-copy-selection"
                       (equal ta-copied "TEXTAREA_COPY_OK")
                       (format "car-kill-ring=%S" (car kill-ring))))

    ;; 3d. Real-input two-way clipboard via xdotool (Emacs <-> Web) on X11
    (when (eq window-system 'x)
      (let ((outer-xid (ecef-test-frame-outer-xid))
            (inner-xid (ecef-test-frame-xid)))
        (switch-to-buffer "*scratch*")
        (with-current-buffer "*scratch*"
          (erase-buffer)
          (insert "EMACS_CLIP_A")
          (set-mark (point-min))
          (goto-char (point-max))
          (activate-mark))
        (redisplay t)
        (ecef-test-focus-emacs-frame)
        (ecef-test-await (memq (ecef-test-x-focus) (list outer-xid inner-xid)) 5)
        (ecef-test-sleep 0.1)
        (kill-new "sentinel-before-real-mw")
        (ecef-test-xdotool "key" "alt+w")
        (let ((emacs-copied (ecef-test-await
                             (let ((k (car kill-ring)))
                               (and (equal k "EMACS_CLIP_A") k))
                             5)))
          (switch-to-buffer buf)
          (redisplay t)
          (ecef-test-await-geom xid (selected-window) 8)
          (ecef-test-js vid "(function(){
            var ta = document.getElementById('clip-ta');
            ta.value = '';
            ta.focus();
            return document.activeElement === ta;
          })()" 0)
          (with-current-buffer buf
            (ecef--set-buffer-focus buf t))
          (ecef-test-await (and (buffer-local-value 'ecef--insert buf)
                                (ecef-test--x-focus-in-p xid))
                           5)
          (ecef-test-sleep 0.15)
          (ecef-test-xdotool "key" "ctrl+v")
          (let ((web-pasted (ecef-test-await
                             (let ((v (ecef-test-js vid "document.getElementById('clip-ta').value" 0)))
                               (and (equal v "EMACS_CLIP_A") v))
                             5)))
            (ecef-test-xdotool "key" "ctrl+a")
            (ecef-test-sleep 0.05)
            (ecef-test-xdotool "type" "--delay" "25" "WEB_CLIP_B")
            (ecef-test-await
             (equal (ecef-test-js vid "document.getElementById('clip-ta').value" 0) "WEB_CLIP_B")
             5)
            (ecef-test-xdotool "key" "ctrl+a")
            (ecef-test-await
             (equal (ecef-test-js vid "(function(){var ta=document.getElementById('clip-ta');return ta.value.slice(ta.selectionStart,ta.selectionEnd);})()" 0)
                    "WEB_CLIP_B")
             5)
            (ecef-test-xdotool "key" "ctrl+c")
            (ecef-test-sleep 0.15)
            (ecef-test-xdotool "key" "ctrl+g")
            (ecef-test-await (not (buffer-local-value 'ecef--insert buf)) 5)
            (switch-to-buffer "*scratch*")
            (with-current-buffer "*scratch*"
              (erase-buffer))
            (redisplay t)
            (ecef-test-focus-emacs-frame)
            (ecef-test-await (memq (ecef-test-x-focus) (list outer-xid inner-xid)) 5)
            (ecef-test-sleep 0.1)
            (ecef-test-xdotool "key" "ctrl+y")
            (let ((scratch-pasted (ecef-test-await
                                   (with-current-buffer "*scratch*"
                                     (let ((s (buffer-string)))
                                       (and (not (string-empty-p s)) s)))
                                   5)))
              (ecef-test-report "clipboard-real-input-two-way"
                               (and (equal emacs-copied "EMACS_CLIP_A")
                                    (equal web-pasted "EMACS_CLIP_A")
                                    (stringp scratch-pasted)
                                    (string-match-p "WEB_CLIP_B" scratch-pasted))
                               (format "emacs=%S web=%S scratch=%S"
                                       emacs-copied web-pasted scratch-pasted)))
            (switch-to-buffer buf)
            (redisplay t)
            (ecef-test-await-geom xid (selected-window) 8)
            (ecef-test-xdotool "windowfocus" "--sync" (number-to-string outer-xid))
            (ecef-test-sleep 0.1)))))

    ;;;; 4. Downloads (accept, move, cancel, and Host::downloads_ cleanup)

    (let* ((dl-dir (file-name-as-directory (expand-file-name "dl-out" ecef-test-out-dir)))
           (dl-accept (expand-file-name "accepted.txt" dl-dir))
           (dl-stale (expand-file-name "should-not-move.txt" dl-dir))
           (dl-moved (expand-file-name "moved.txt" dl-dir)))
      (make-directory dl-dir t)

      ;; 4a. Accept download via ecef--handle-download -> completed at target path
      (setq ecef-test--dl-mode 'accept
            ecef-test--dl-dest dl-accept
            ecef-test--dl-strip-accept-path nil)
      (let ((t7 (float-time)))
        (ecef-test-js vid "document.getElementById('dl-link').click(); 1" 0)
        (let* ((ev (ecef-test-await
                    (ecef-test-find-event ecef--evt-download t7 vid
                                         (lambda (d) (equal (plist-get d :state) "completed")))
                    10))
               (dl-id (and ev (plist-get (nth 4 ev) :id)))
               (got-path (and ev (plist-get (nth 4 ev) :path)))
               (content (ecef-test--file-contents dl-accept))
               (rec (and dl-id (alist-get dl-id ecef--downloads))))
          (ecef-test-report "download-accept"
                           (and ev
                                (equal got-path dl-accept)
                                (equal content ecef-test-feat-dl-body)
                                (eq (plist-get rec :state) 'completed))
                           (format "id=%S path=%S ok-body=%S rec-state=%S"
                                   dl-id got-path (equal content ecef-test-feat-dl-body)
                                   (plist-get rec :state)))

          ;; 4b. Verify Host::downloads_ erased the completed+moved entry:
          ;; a follow-up move must be a no-op and emit no new completed event.
          (when dl-id
            (let ((t8 (float-time)))
              (ecef--download-action vid dl-id "move" dl-stale)
              (ecef-test-js vid "1" 0)
              (ecef-test-sleep 0.15)
              (let ((dup (ecef-test-find-event ecef--evt-download t8 vid
                                              (lambda (d) (eql (plist-get d :id) dl-id)))))
                (ecef-test-report "download-completed-erased"
                                 (and (null dup)
                                      (not (file-exists-p dl-stale))
                                      (file-exists-p dl-accept))
                                 (format "dup=%S stale-exists=%S"
                                         (not (null dup)) (file-exists-p dl-stale))))))))

      ;; 4c. Accept without path -> completes in staging -> explicit move -> erased
      (setq ecef-test--dl-mode 'accept
            ecef-test--dl-dest dl-moved
            ecef-test--dl-strip-accept-path t)
      (let ((t9 (float-time)))
        (ecef-test-js vid "document.getElementById('dl-link').click(); 1" 0)
        (let* ((ev-staged (ecef-test-await
                           (ecef-test-find-event ecef--evt-download t9 vid
                                                (lambda (d) (equal (plist-get d :state) "completed")))
                           10))
               (dl-id (and ev-staged (plist-get (nth 4 ev-staged) :id)))
               (staged-path (and ev-staged (plist-get (nth 4 ev-staged) :path))))
          (setq ecef-test--dl-strip-accept-path nil)
          (if (and dl-id (stringp staged-path) (file-exists-p staged-path)
                   (not (equal staged-path dl-moved)))
              (let ((t10 (float-time)))
                (ecef--download-action vid dl-id "move" dl-moved)
                (let* ((ev-mv (ecef-test-await
                               (ecef-test-find-event ecef--evt-download t10 vid
                                                    (lambda (d)
                                                      (and (eql (plist-get d :id) dl-id)
                                                           (equal (plist-get d :state) "completed"))))
                               8))
                       (content (ecef-test--file-contents dl-moved)))
                  (ecef-test-report "download-move"
                                   (and ev-mv
                                        (equal (plist-get (nth 4 ev-mv) :path) dl-moved)
                                        (equal content ecef-test-feat-dl-body)
                                        (not (file-exists-p staged-path)))
                                   (format "path=%S staged-gone=%S"
                                           (and ev-mv (plist-get (nth 4 ev-mv) :path))
                                           (not (file-exists-p staged-path))))
                  ;; Follow-up move after finishMovedDownload must also be a no-op
                  (let ((t10b (float-time)))
                    (ecef--download-action vid dl-id "move" dl-stale)
                    (ecef-test-js vid "1" 0)
                    (ecef-test-sleep 0.15)
                    (let ((dup (ecef-test-find-event ecef--evt-download t10b vid
                                                    (lambda (d) (eql (plist-get d :id) dl-id)))))
                      (ecef-test-report "download-moved-erased"
                                       (and (null dup)
                                            (not (file-exists-p dl-stale))
                                            (file-exists-p dl-moved))
                                       (format "dup=%S stale-exists=%S"
                                               (not (null dup)) (file-exists-p dl-stale)))))))
            (ecef-test-report "download-move" nil
                             (format "staging failed: id=%S path=%S" dl-id staged-path)))))

      ;; 4d. Cancel download via C-g in read-file-name prompt
      (setq ecef-test--dl-mode 'cancel
            ecef-test--dl-strip-accept-path nil)
      (let ((t11 (float-time)))
        (ecef-test-js vid "document.getElementById('dl-link').click(); 1" 0)
        (let* ((ev (ecef-test-await
                    (ecef-test-find-event ecef--evt-download t11 vid
                                         (lambda (d) (equal (plist-get d :state) "cancelled")))
                    10))
               (dl-id (and ev (plist-get (nth 4 ev) :id)))
               (rec (and dl-id (alist-get dl-id ecef--downloads))))
          (ecef-test-report "download-cancel"
                           (and ev (eq (plist-get rec :state) 'cancelled))
                           (format "id=%S rec-state=%S" dl-id (plist-get rec :state)))))

      ;; 4e. Download prompt triggered while in insert mode returns focus to Emacs,
      ;; then restores insert mode on accept.
      (let* ((dl-ins (expand-file-name "from-insert.txt" dl-dir))
             (ins-during :unset)
             (x11-focus-during 0)
             (outer-xid (ecef-test-frame-outer-xid))
             (inner-xid (ecef-test-frame-xid)))
        (with-current-buffer buf
          (ecef--set-buffer-focus buf t))
        (ecef-test-await (eql (ecef-test-x-focus) xid) 5)
        (setq ecef-test--dl-mode 'accept
              ecef-test--dl-dest dl-ins
              ecef-test--dl-strip-accept-path nil
              ecef-test--dl-on-prompt
              (lambda ()
                (setq ins-during (buffer-local-value 'ecef--insert buf))
                ;; Wait briefly for host to process SET_FOCUS false
                (let ((dl (+ (float-time) 2.0)))
                  (while (and (eql (setq x11-focus-during (ecef-test-x-focus)) xid)
                              (< (float-time) dl))
                    (call-process "sleep" nil nil nil "0.02")))))
        (let ((t12 (float-time)))
          (ecef-test-js vid "document.getElementById('dl-link').click(); 1" 0)
          (let ((ev (ecef-test-await
                     (ecef-test-find-event ecef--evt-download t12 vid
                                          (lambda (d) (equal (plist-get d :state) "completed")))
                     10)))
            (setq ecef-test--dl-on-prompt nil)
            (ecef-test-report "download-insert-returns-focus"
                             (and ev
                                  (null ins-during)
                                  (or (with-current-buffer buf (derived-mode-p 'exwm-mode))
                                      (memq x11-focus-during (list outer-xid inner-xid)))
                                  (buffer-local-value 'ecef--insert buf))
                             (format "ev=%S ins-during=%S x11-during=%S outer=%S inner=%S ins-after=%S"
                                     (not (null ev)) ins-during x11-focus-during outer-xid inner-xid
                                     (buffer-local-value 'ecef--insert buf)))))
        (with-current-buffer buf
          (ecef--set-buffer-focus buf nil))
        (ecef-test-sleep 0.1))

      ;; 4f. ecef-download-action-alist: auto-save with collision avoidance & auto-open
      ;; without invoking read-file-name.  Use setq + unwind-protect because
      ;; ecef-test-await yields out of the generator, unwinding dynamic let bindings.
      (let* ((auto-dir (file-name-as-directory (expand-file-name "auto-dl" dl-dir)))
             (orig-dl-dir ecef-download-directory)
             (orig-dl-alist ecef-download-action-alist)
             (prompt-called nil))
        (unwind-protect
            (progn
              (setq ecef-download-directory auto-dir
                    ecef-download-action-alist '(("sample\\.txt\\'" . ecef-download-save))
                    ecef-test--dl-on-prompt (lambda () (setq prompt-called t)))
              (let ((t12b (float-time)))
                (ecef-test-js vid "document.getElementById('dl-link').click(); 1" 0)
                (let* ((ev1 (ecef-test-await
                             (ecef-test-find-event ecef--evt-download t12b vid
                                                  (lambda (d) (equal (plist-get d :state) "completed")))
                             10))
                       (p1 (and ev1 (plist-get (nth 4 ev1) :path)))
                       (t12c (float-time)))
                  (ecef-test-js vid "document.getElementById('dl-link').click(); 1" 0)
                  (let* ((ev2 (ecef-test-await
                               (ecef-test-find-event ecef--evt-download t12c vid
                                                    (lambda (d) (equal (plist-get d :state) "completed")))
                               10))
                         (p2 (and ev2 (plist-get (nth 4 ev2) :path))))
                    (ecef-test-report "download-action-alist-save"
                                     (and ev1 ev2
                                          (not prompt-called)
                                          (equal p1 (expand-file-name "sample.txt" auto-dir))
                                          (equal p2 (expand-file-name "sample-1.txt" auto-dir))
                                          (equal (ecef-test--file-contents p1) ecef-test-feat-dl-body)
                                          (equal (ecef-test--file-contents p2) ecef-test-feat-dl-body))
                                     (format "prompt=%S p1=%S p2=%S" prompt-called p1 p2)))))
              ;; 4g. ecef-download-open: auto-saves and opens text file in Emacs on completion
              (setq ecef-download-action-alist '(("sample\\.txt\\'" . ecef-download-open)))
              (let ((t12d (float-time)))
                (ecef-test-js vid "document.getElementById('dl-link').click(); 1" 0)
                (let* ((ev3 (ecef-test-await
                             (ecef-test-find-event ecef--evt-download t12d vid
                                                  (lambda (d) (equal (plist-get d :state) "completed")))
                             10))
                       (p3 (and ev3 (plist-get (nth 4 ev3) :path)))
                       (opened-buf (and p3 (ecef-test-await (find-buffer-visiting p3) 5))))
                  (ecef-test-report "download-action-alist-open"
                                   (and ev3
                                        (not prompt-called)
                                        (equal p3 (expand-file-name "sample-2.txt" auto-dir))
                                        (buffer-live-p opened-buf))
                                   (format "prompt=%S p3=%S buf=%S" prompt-called p3 opened-buf))
                  (when (buffer-live-p opened-buf)
                    (kill-buffer opened-buf)))))
          (setq ecef-download-directory orig-dl-dir
                ecef-download-action-alist orig-dl-alist
                ecef-test--dl-on-prompt nil))))

    ;;;; 5. Caret mode still works after navigation (lazy injection, no accumulated user scripts)
    (let ((page2-url (format "http://127.0.0.1:%d/page2.html" (cdr srv)))
          (t13 (float-time)))
      (with-current-buffer buf (ecef-open page2-url))
      (ecef-test-await
       (ecef-test-find-event ecef--evt-load-state t13 vid
                            (lambda (d) (equal (plist-get d :state) "succeeded")))
       10)
      (ecef-test-sleep 0.1)
      (let ((before-nav (ecef-test-js vid "typeof window.__ecefCaret" 1)))
        (with-current-buffer buf (ecef-caret-mode))
        (let ((started (ecef-test-await
                        (and ecef-caret--state
                             (not (plist-get ecef-caret--state :starting))
                             (eql (ecef-test-js vid "document.querySelectorAll('[data-ecef-caret]').length" 1) 1))
                        6)))
          (ecef-test-report "caret-works-after-navigation"
                           (and (equal before-nav "undefined")
                                (not (null started)))
                           (format "before=%S started=%S" before-nav (not (null started)))))
        (with-current-buffer buf (ecef-caret-exit))
        (ecef-test-await (null ecef-caret--state) 4)))

    ;;;; 5b. HTML5 Fullscreen: zero tab-bar-lines, hold 5s idle, Escape exits & restores
    (let* ((frame (selected-frame))
           (orig-tb (frame-parameter frame 'tab-bar-lines)))
      (set-frame-parameter frame 'tab-bar-lines 1)
      (redisplay t)
      (ecef-test-sleep 0.15)
      (unwind-protect
          (let* ((pre-w (frame-parameter frame 'width))
                 (pre-h (frame-parameter frame 'height))
                 (t14 (float-time)))
            (with-current-buffer buf
              (ecef--set-buffer-focus buf t))
            (ecef-test-await (eql (ecef-test-x-focus) xid) 5)
            (ecef-test-js vid "document.getElementById('fs-btn').focus(); 1" 0)
            (ecef-test-xdotool "key" "space")
            (let ((ev-enter (ecef-test-await
                             (and (ecef-test-find-event ecef--evt-fullscreen t14 vid
                                                       (lambda (d) (eq (plist-get d :enter) t)))
                                  (buffer-local-value 'ecef--fullscreen-state buf)
                                  (eq (ecef-test-js vid "Boolean(document.fullscreenElement)" 0) t))
                             8)))
              (ecef-test-report "fullscreen-enter" (not (null ev-enter))
                               (format "state=%S fsEl=%S tb=%S"
                                       (not (null (buffer-local-value 'ecef--fullscreen-state buf)))
                                       (ecef-test-js vid "Boolean(document.fullscreenElement)" 0)
                                       (frame-parameter frame 'tab-bar-lines)))
              (when ev-enter
                (let* ((toplevel (buffer-local-value 'ecef--toplevel buf))
                       (outer-xid (let ((s (frame-parameter frame 'outer-window-id)))
                                    (and (stringp s) (string-to-number s))))
                       (scr-w (display-pixel-width frame))
                       (scr-h (display-pixel-height frame))
                       (toplevel-covers-p
                        (lambda ()
                          (let* ((xi (ecef-test-x-info xid))
                                 (tree (ecef-test-call "xwininfo" "-root" "-tree"))
                                 (xid-hex (format "0x%x" xid))
                                 (outer-hex (and outer-xid (format "0x%x" outer-xid)))
                                 (pos-xid (and tree (string-match-p (regexp-quote xid-hex) tree)))
                                 (pos-outer (and tree outer-hex
                                                 (string-match-p (regexp-quote outer-hex) tree)))
                                 ;; `xwininfo -root -tree' lists children top-to-bottom,
                                 ;; so a window stacked above the Emacs frame appears first.
                                 (above (and pos-xid pos-outer (< pos-xid pos-outer))))
                            (list :ok (and (equal (plist-get xi :map-state) "IsViewable")
                                           (eql (plist-get xi :abs-x) 0)
                                           (eql (plist-get xi :abs-y) 0)
                                           (eql (plist-get xi :w) scr-w)
                                           (eql (plist-get xi :h) scr-h)
                                           above)
                                  :xi xi :scr (cons scr-w scr-h) :above above))))
                       (enter-check (if toplevel
                                        (funcall toplevel-covers-p)
                                      (list :ok (eql (frame-parameter frame 'tab-bar-lines) 0)
                                            :tb (frame-parameter frame 'tab-bar-lines)))))
                  ;; Hold idle for 5.0 s with zero synthetic input to verify
                  ;; fullscreen stays stable and the tab bar remains hidden
                  ;; (tab-bar-lines=0 in reparent mode; full-screen X11 client
                  ;; stacked above Emacs frame in EXWM toplevel mode).
                  (ecef-test-sleep 5.0)
                  (let* ((hold-check (if toplevel
                                         (funcall toplevel-covers-p)
                                       (list :ok (eql (frame-parameter frame 'tab-bar-lines) 0)
                                             :tb (frame-parameter frame 'tab-bar-lines))))
                         (still-fs (and (buffer-local-value 'ecef--fullscreen-state buf)
                                        (eq (ecef-test-js vid "Boolean(document.fullscreenElement)" 0) t)
                                        (plist-get hold-check :ok))))
                    (ecef-test-report "fullscreen-idle-5s-and-tab-bar-hidden"
                                     (and (plist-get enter-check :ok) still-fs)
                                     (format "toplevel=%S enter=%S hold=%S fsEl=%S"
                                             toplevel enter-check hold-check
                                             (ecef-test-js vid "Boolean(document.fullscreenElement)" 0)))))
                (let ((t15 (float-time)))
                  (ecef-test-xdotool "key" "Escape")
                  (let* ((ev-exit (ecef-test-await
                                   (and (ecef-test-find-event ecef--evt-fullscreen t15 vid
                                                             (lambda (d) (null (plist-get d :enter))))
                                        (null (buffer-local-value 'ecef--fullscreen-state buf))
                                        (null (ecef-test-js vid "Boolean(document.fullscreenElement)" 0)))
                                   8))
                         (dims-ok (ecef-test-await
                                   (and (eql (frame-parameter frame 'width) pre-w)
                                        (eql (frame-parameter frame 'height) pre-h)
                                        (eql (frame-parameter frame 'tab-bar-lines) 1))
                                   5)))
                    (ecef-test-report "fullscreen-escape-exits-and-restores"
                                     (and (not (null ev-exit)) (not (null dims-ok)))
                                     (format "exit=%S pre=(%sx%s) post=(%sx%s) tb=%S"
                                             (not (null ev-exit)) pre-w pre-h
                                             (frame-parameter frame 'width)
                                             (frame-parameter frame 'height)
                                             (frame-parameter frame 'tab-bar-lines))))))))
        (when (frame-live-p frame)
          (set-frame-parameter frame 'tab-bar-lines orig-tb))))

    ;;;; 6. Killing a focused reparented view cleanly returns X11 focus to Emacs
    (let ((outer-xid (ecef-test-frame-outer-xid))
          (inner-xid (ecef-test-frame-xid)))
      (with-current-buffer buf
        (ecef--set-buffer-focus buf t))
      (ecef-test-await (eql (ecef-test-x-focus) xid) 5)
      (kill-buffer buf)
      (let ((returned (ecef-test-await
                       (let ((f (ecef-test-x-focus)))
                         (and (memq f (list outer-xid inner-xid)) f))
                       5)))
        (ecef-test-report "kill-focused-view-returns-focus"
                         (and (not (null returned))
                              (null ecef--focused-buffer))
                         (format "x11-focus=%S outer=%S inner=%S focused-buf=%S"
                                 returned outer-xid inner-xid ecef--focused-buffer))))

    ;;;; 7. Background tab timers, Web Notifications, idle CPU, and freeze exemption
    (let* ((bg-url (format "http://127.0.0.1:%d/bg-timer.html" (cdr srv)))
           (bg-buf (ecef-test-open bg-url 20))
           (bg-vid (buffer-local-value 'ecef--id bg-buf)))
      ;; 7a. Default 5-min freeze delay: 1s JS timer fires while hidden without freezing
      (ecef-test-js bg-vid "window.armTimer(1000, null); 1" 0)
      (switch-to-buffer "*scratch*")
      (redisplay t)
      (ecef-test-await (eq (ecef-test-js bg-vid "window.__timerFired" 0) t) 5)
      (let* ((fired (ecef-test-js bg-vid "window.__timerFired" 0))
             (elapsed (ecef-test-js bg-vid "window.__timerElapsed" 0))
             (fc (ecef-test-js bg-vid "window.__freezeCount" 0)))
        (ecef-test-report "hidden-tab-1s-timer-fires"
                         (and (eq fired t)
                              (integerp elapsed) (>= elapsed 900) (<= elapsed 2500)
                              (eql fc 0))
                         (format "fired=%S elapsed=%Sms freezeCount=%S" fired elapsed fc)))

      ;; 7b. Idle CPU of hidden unfrozen view stays low
      (let* ((host-pid (plist-get (ecef-module-stats) :host-pid))
             (cpu-pct (if (and (integerp host-pid) (> host-pid 0))
                          (ecef-test--tree-cpu-pct host-pid 2.0)
                        999.0)))
        (ecef-test-report "hidden-tab-idle-cpu-low"
                         (<= cpu-pct 3.0)
                         (format "cpu=%.2f%% pid=%S" cpu-pct host-pid)))

      ;; 7c. Hidden tab Web Notification fires on schedule without returning to visibility
      (switch-to-buffer bg-buf)
      (redisplay t)
      (let ((ecef-permission-memory nil)
            (allow-fn (lambda (_prompt) t)))
        (advice-add 'y-or-n-p :override allow-fn)
        (unwind-protect
            (progn
              (ecef-test-js bg-vid "window.requestNotifPerm(); 1" 0)
              (let ((perm (ecef-test-await
                           (let ((p (ecef-test-js bg-vid "window.__notifPerm" 0)))
                             (and (stringp p) (not (equal p "pending")) p))
                           8)))
                (let ((t-notif (float-time)))
                  (ecef-test-js bg-vid "window.armTimer(1000, 'bg-t1'); 1" 0)
                  (switch-to-buffer "*scratch*")
                  (redisplay t)
                  (let* ((ev (ecef-test-await
                              (ecef-test-find-event ecef--evt-notification t-notif nil
                                                   (lambda (d) (equal (plist-get d :tag) "bg-t1")))
                              5))
                         (still-hidden (null (get-buffer-window bg-buf t)))
                         (dt (and ev (- (car ev) t-notif))))
                    (ecef-test-report "hidden-tab-notification-fires"
                                     (and (equal perm "granted")
                                          ev still-hidden
                                          (<= dt 3.5)
                                          (equal (plist-get (nth 4 ev) :title) "BG Timer"))
                                     (format "perm=%S ev=%S hidden=%S dt=%.2fs"
                                             perm (not (null ev)) still-hidden (or dt -1.0)))))))
          (advice-remove 'y-or-n-p allow-fn)))
      (kill-buffer bg-buf))

    ;; 7d. Short ECEF_FREEZE_DELAY_MS: idle tab freezes, notification-granted tab stays exempt
    (let ((real-host ecef-host-program)
          (fast-freeze-host (expand-file-name "fast-freeze-host.sh" ecef-test-feat-dir))
          (allow-fn (lambda (_prompt) t)))
      (with-temp-file fast-freeze-host
        (insert (format "#!/bin/sh\nexport ECEF_FREEZE_DELAY_MS=150\nexec %s \"$@\"\n"
                        (shell-quote-argument real-host))))
      (set-file-modes fast-freeze-host #o755)
      (ecef-stop t)
      (ecef-test-sleep 0.2)
      (advice-add 'y-or-n-p :override allow-fn)
      (unwind-protect
          (let* ((ecef-host-program fast-freeze-host)
                 (ecef-permission-memory nil)
                 (idle-url (format "http://127.0.0.1:%d/bg-timer.html" (cdr srv)))
                 (notif-url (format "http://localhost:%d/bg-timer.html" (cdr srv)))
                 (idle-buf (ecef-test-open idle-url 20))
                 (idle-vid (buffer-local-value 'ecef--id idle-buf))
                 (notif-buf (ecef-test-open notif-url 20))
                 (notif-vid (buffer-local-value 'ecef--id notif-buf)))
            (ecef-test-js notif-vid "window.requestNotifPerm(); 1" 0)
            (let ((perm (ecef-test-await
                         (let ((p (ecef-test-js notif-vid "window.__notifPerm" 0)))
                           (and (stringp p) (not (equal p "pending")) p))
                         8))
                  (t-ex (float-time)))
              (ecef-test-js notif-vid "window.armTimer(600, 'bg-exempt'); 1" 0)
              ;; Hide both tabs: idle-buf should freeze after 150ms, notif-buf stays exempt
              (switch-to-buffer "*scratch*")
              (redisplay t)
              (let ((ev (ecef-test-await
                         (ecef-test-find-event ecef--evt-notification t-ex nil
                                              (lambda (d) (equal (plist-get d :tag) "bg-exempt")))
                         5)))
                (switch-to-buffer notif-buf)
                (redisplay t)
                (ecef-test-sleep 0.1)
                (let ((notif-fc (ecef-test-js notif-vid "window.__freezeCount" 0)))
                  (ecef-test-report "notification-origin-exempt-from-freeze"
                                   (and (equal perm "granted") ev (eql notif-fc 0))
                                   (format "perm=%S ev=%S freezeCount=%S"
                                           perm (not (null ev)) notif-fc)))
                (switch-to-buffer idle-buf)
                (redisplay t)
                (ecef-test-sleep 0.15)
                (let ((idle-fc (ecef-test-js idle-vid "window.__freezeCount" 0))
                      (alive (ecef-test-js idle-vid "document.getElementById('status').textContent" 0)))
                  (ecef-test-report "long-idle-hidden-tab-freezes-and-resumes"
                                   (and (integerp idle-fc) (>= idle-fc 1)
                                        (equal alive "ready"))
                                   (format "freezeCount=%S alive=%S" idle-fc alive)))))
            (kill-buffer notif-buf)
            (kill-buffer idle-buf))
        (advice-remove 'y-or-n-p allow-fn)
        (ecef-stop t)))))
