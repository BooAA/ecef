;;; popup-ext.el --- Context menu & <select> popup regression tests -*- lexical-binding: t; -*-
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:
;; Popup regression tests:
;; - right-click press-hold-release opens context menu and cancels cleanly
;; - C-g cancelling <select> stays in normal mode (dfg-c3-8)
;; - no-toolkit CJK <select> menu via minibuffer without mojibake/freeze (dfg-c2-8, dfg-c3-12)

;;; Code:

(require 'ecef-test-lib)

(defvar ecef-test-pext-dir
  (file-name-as-directory (expand-file-name "popup-ext" ecef-test-out-dir)))
(make-directory ecef-test-pext-dir t)

(with-temp-file (expand-file-name "popup.html" ecef-test-pext-dir)
  (insert "<!doctype html><html><head><meta charset='utf-8'><title>PopupExt</title>
<style>html,body{margin:0;padding:16px;font-family:sans-serif;}
select,a{display:block;margin:12px 0;font-size:16px;width:240px;height:40px;}</style>
</head><body>
<a id='lnk' href='https://example.test/ctx'>Context Link</a>
<p id='seltxt' style='margin:12px 0;font-size:18px;width:240px;height:36px;'>NEW_COPIED_TEXT</p>
<select id='sel' onchange='window.__selVal=this.value'>
  <option value='a'>Alpha</option>
  <option value='b'>Bravo</option>
  <option value='c'>Charlie</option>
</select>
<select id='cjksel' onchange='window.__cjkVal=this.value'>
  <option value='zh'>zh: 中文選項一</option>
  <option value='ja'>ja: 日本語テスト</option>
  <option value='ko'>ko: 한국어 메뉴</option>
</select>
<script>window.__selVal='a'; window.__cjkVal='zh';</script>
</body></html>"))

(defun ecef-test-pext--view-origin (buf)
  "Return (ABS-X . ABS-Y) of the view X11 window for BUF."
  (let ((info (ecef-test-x-info (buffer-local-value 'ecef--xid buf))))
    (cons (or (plist-get info :abs-x) 0)
          (or (plist-get info :abs-y) 0))))

(defmacro ecef-test-pext--elem-center (vid id)
  "Return (CX . CY) in view-local coordinates for element ID in view VID."
  `(let ((r (ecef-test-js
             ,vid
             (format "(function(){var b=document.getElementById(%S).getBoundingClientRect();return [b.left+40,b.top+b.height/2];})()" ,id)
             0)))
     (cons (round (nth 0 r)) (round (nth 1 r)))))

(ecef-test-deftest
  (delete-other-windows)
  (let* ((srv (ecef-test-http-start ecef-test-pext-dir))
         (url (format "http://127.0.0.1:%d/popup.html" (cdr srv)))
         (buf (ecef-test-open url))
         (vid (buffer-local-value 'ecef--id buf))
         (xid (buffer-local-value 'ecef--xid buf)))
    (ecef-test-await (equal (buffer-local-value 'ecef--title buf) "PopupExt") 15)
    (ecef-test-await-geom xid (selected-window) 10)
    (ecef-test-sleep 0.2)

    ;; 1. Right-click press-hold-release on link -> UI_REQUEST(context_menu) + minibuffer, C-g cancels cleanly
    (let* ((orig (ecef-test-pext--view-origin buf))
           (pt (ecef-test-pext--elem-center vid "lnk"))
           (cx (+ (car orig) (car pt)))
           (cy (+ (cdr orig) (cdr pt)))
           (t0 (float-time))
           (held-mb nil))
      (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy)
                        "mousedown" "3" "sleep" "0.25")
      (setq held-mb (and (active-minibuffer-window) t))
      (ecef-test-xdotool "mouseup" "3")
      (let ((ev (ecef-test-await
                 (ecef-test-find-event ecef--evt-ui-request t0 vid
                                      (lambda (d) (equal (plist-get d :kind) "context_menu")))
                 6))
            (mb-open (ecef-test-await (active-minibuffer-window) 5)))
        (when mb-open
          (ecef-test-xdotool "key" "ctrl+g")
          (ecef-test-await (not (active-minibuffer-window)) 5))
        (let ((lurl (and ev (plist-get (nth 4 ev) :linkUrl))))
          (ecef-test-report "popup-right-click-hold-release"
                           (and ev (not held-mb) mb-open
                                (not (active-minibuffer-window))
                                (equal lurl "https://example.test/ctx"))
                           (format "held-mb=%S mb=%S linkUrl=%S" held-mb (and mb-open t) lurl)))))

    ;; 2. C-g cancelling <select> stays in normal mode (dfg-c3-8)
    (with-current-buffer buf
      (when ecef--insert (ecef--set-buffer-focus buf nil)))
    (ecef-test-sleep 0.2)
    (let* ((orig (ecef-test-pext--view-origin buf))
           (pt (ecef-test-pext--elem-center vid "sel"))
           (cx (+ (car orig) (car pt)))
           (cy (+ (cdr orig) (cdr pt)))
           (t0 (float-time)))
      (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy) "click" "1")
      (let ((ev (ecef-test-await
                 (ecef-test-find-event ecef--evt-ui-request t0 vid
                                      (lambda (d) (equal (plist-get d :kind) "select")))
                 6))
            (mb-open (ecef-test-await (active-minibuffer-window) 5)))
        (when mb-open
          (ecef-test-xdotool "key" "ctrl+g")
          (ecef-test-await (not (active-minibuffer-window)) 5))
        (ecef-test-sleep 0.15)
        (let ((val (ecef-test-js vid "document.getElementById('sel').value" 0))
              (ins (buffer-local-value 'ecef--insert buf))
              (o-opened nil))
          (ecef-test-xdotool "key" "o")
          (setq o-opened (and (ecef-test-await (active-minibuffer-window) 3) t))
          (when o-opened
            (ecef-test-xdotool "key" "ctrl+g")
            (ecef-test-await (not (active-minibuffer-window)) 5))
          (ecef-test-report "popup-select-cg-cancel-stays-normal"
                           (and ev mb-open (equal val "a") (not ins) o-opened)
                           (format "ev=%s mb=%S val=%S insert=%S o-opened=%S"
                                   (and ev t) (and mb-open t) val ins o-opened)))))

    ;; 3. No-toolkit CJK <select> menu via real minibuffer: intact UTF-8 labels, no freeze (dfg-c2-8, dfg-c3-12)
    (let* ((orig (ecef-test-pext--view-origin buf))
           (pt (ecef-test-pext--elem-center vid "cjksel"))
           (cx (+ (car orig) (car pt)))
           (cy (+ (cdr orig) (cdr pt)))
           (t0 (float-time))
           (seen-cands nil)
           (saved-pm ecef-popup-menus))
      (setq ecef-popup-menus 'always)
      (ecef-test-xdotool "mousemove" "--sync" (number-to-string cx) (number-to-string cy) "click" "1")
      (let ((ev (ecef-test-await
                 (ecef-test-find-event ecef--evt-ui-request t0 vid
                                      (lambda (d) (equal (plist-get d :kind) "select")))
                 6))
            (mb (ecef-test-await (active-minibuffer-window) 5)))
        (when mb
          (setq seen-cands (with-current-buffer (window-buffer mb)
                             (all-completions "" minibuffer-completion-table)))
          ;; Complete "ja: 日本語テスト" via real keystrokes in the minibuffer.
          (ecef-test-xdotool "type" "--delay" "20" "ja")
          (ecef-test-xdotool "key" "Tab" "Return")
          (ecef-test-await (not (active-minibuffer-window)) 5))
        (setq ecef-popup-menus saved-pm)
        (let ((val (ecef-test-await
                    (let ((v (ecef-test-js vid "window.__cjkVal" 0)))
                      (and (equal v "ja") v))
                    5)))
          (ecef-test-report "popup-notk-cjk-select-minibuffer"
                           (and ev mb
                                (member "zh: 中文選項一" seen-cands)
                                (member "ja: 日本語テスト" seen-cands)
                                (member "ko: 한국어 메뉴" seen-cands)
                                (equal val "ja"))
                           (format "ev=%s mb=%S cands=%S val=%S"
                                   (and ev t) (and mb t) seen-cands val))))

    ;; 4. Context-menu "Copy selection" (normal mode) and "Copy link" (insert mode)
    ;;    update both `kill-ring' and system clipboard without stale-sync race.
    (let* ((orig (ecef-test-pext--view-origin buf))
           (pt-sel (ecef-test-pext--elem-center vid "seltxt"))
           (pt-lnk (ecef-test-pext--elem-center vid "lnk")))
      ;; Normal mode: Copy selection
      (with-current-buffer buf
        (when ecef--insert (ecef--set-buffer-focus buf nil)))
      (kill-new "OLD_CLIP")
      (gui-set-selection 'CLIPBOARD "OLD_CLIP")
      (ecef-test-js vid "(function(){var el=document.getElementById('seltxt');var r=document.createRange();r.selectNodeContents(el);var s=window.getSelection();s.removeAllRanges();s.addRange(r);return s.toString();})()" 0)
      (ecef-test-sleep 0.15)
      (let ((t0 (float-time)))
        (ecef-test-xdotool "mousemove" "--sync"
                          (number-to-string (+ (car orig) (car pt-sel)))
                          (number-to-string (+ (cdr orig) (cdr pt-sel)))
                          "click" "3")
        (let ((mb (ecef-test-await (active-minibuffer-window) 5)))
          (when mb
            (ecef-test-xdotool "type" "--delay" "15" "Copy selection")
            (ecef-test-xdotool "key" "Return")
            (ecef-test-await (not (active-minibuffer-window)) 5)))
        (let ((clip (ecef-test-await
                     (let ((c (ignore-errors (gui-get-selection 'CLIPBOARD))))
                       (and (equal c "NEW_COPIED_TEXT") c))
                     5))
              (yanked (with-temp-buffer
                        (ignore-errors (yank))
                        (buffer-string))))
          (ecef-test-report "popup-ctx-copy-selection-normal"
                           (and (equal clip "NEW_COPIED_TEXT")
                                (equal yanked "NEW_COPIED_TEXT"))
                           (format "yanked=%S clip=%S t0=%.1f" yanked clip t0))))

      ;; Insert mode: Copy link (no stale OLD_CLIP push on refocus)
      (kill-new "OLD_CLIP")
      (gui-set-selection 'CLIPBOARD "OLD_CLIP")
      (with-current-buffer buf
        (ecef--set-buffer-focus buf t))
      (ecef-test-await (buffer-local-value 'ecef--insert buf) 5)
      (ecef-test-sleep 0.15)
      (ecef-test-xdotool "mousemove" "--sync"
                        (number-to-string (+ (car orig) (car pt-lnk)))
                        (number-to-string (+ (cdr orig) (cdr pt-lnk)))
                        "click" "3")
      (let ((mb (ecef-test-await (active-minibuffer-window) 5)))
        (when mb
          (ecef-test-xdotool "type" "--delay" "15" "Copy link")
          (ecef-test-xdotool "key" "Return")
          (ecef-test-await (not (active-minibuffer-window)) 5)))
      (let ((clip (ecef-test-await
                   (let ((c (ignore-errors (gui-get-selection 'CLIPBOARD))))
                     (and (equal c "https://example.test/ctx") c))
                   5))
            (kr (car kill-ring)))
        (ecef-test-report "popup-ctx-copy-link-insert"
                         (and (equal kr "https://example.test/ctx")
                              (equal clip "https://example.test/ctx"))
                         (format "kr=%S clip=%S" kr clip)))))))

;;; popup-ext.el ends here
