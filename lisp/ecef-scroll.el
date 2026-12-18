;;; ecef-scroll.el --- Smart scrolling and two-way clipboard for ecef -*- lexical-binding: t; -*-

;; Copyright (C) 2020 Akira Kyle
;; SPDX-License-Identifier: GPL-3.0-or-later
;; Copyright (C) 2026 ecef contributors

;; Author: ecef contributors
;; Version: 0.1.0
;; Package-Requires: ((emacs "32.0.50"))
;; Keywords: hypermedia, web

;; This file is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published
;; by the Free Software Foundation; either version 3, or (at your
;; option) any later version.
;;
;; This file is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.
;;
;; For a full copy of the GNU General Public License
;; see <https://www.gnu.org/licenses/>.

;;; Commentary:
;; Complete scrolling and two-way clipboard support for `ecef':
;; - Inner scrollable container detection (focused/clicked element,
;;   center element, root document, or largest visible scrollable div,
;;   including Shadow DOM) so SPAs such as Gmail, YouTube, and GitHub
;;   scroll naturally with `j'/`k'/`h'/`l'/`d'/`u'/`SPC'/`g g'/`G'.
;; - Numeric prefix count support (e.g. `5 j', `3 l', `2 d').
;; - `ecef-scroll-page-fraction' for full-page scrolling.
;; - `ecef-scroll-cycle-target' (`g s') to cycle and highlight the active
;;   scrollable container.
;; - Two-way clipboard: `ecef-yank' (`C-y', `[remap yank]'), automatic
;;   kill-ring -> browser sync on entering insert mode, and browser ->
;;   kill-ring sync on leaving insert mode or receiving clipboard text.

;;; Code:

(require 'subr-x)

;; External variables and functions from `ecef.el'.
(defvar ecef--id)
(defvar ecef--internal-world)
(defvar ecef--cmd-clipboard)
(defvar ecef--views)
(defvar ecef-scroll-step)
(defvar ecef-page-mode-map)
(defvar ecef-mode-hook)
(defvar ecef-page-mode-hook)

(declare-function ecef--eval-js "ecef" (view-id code &optional callback world))
(declare-function ecef--add-user-script "ecef" (view-id source &optional world point subframes))
(declare-function ecef--send "ecef" (view-id type payload &optional serial flags))
(declare-function ecef--set-insert "ecef" (val))
(declare-function ecef--sync-user-scripts "ecef" (view-id))

;;;; Customization

(defcustom ecef-scroll-page-fraction 0.9
  "Fraction of the viewport height scrolled by `ecef-scroll-page-down' and up."
  :type 'number
  :group 'ecef)

;;;; JavaScript Scrolling Engine (Isolated World)

(defconst ecef-scroll--js
  "(function () {
  'use strict';
  if (window.__ecefScroll) return;
  var last = null, pinned = null, pending = new WeakMap(), saved = null;
  var cachedTarget = null, cacheY = true, cacheTime = 0;
  var flashEl = null, flashTimer = 0;
  function track(e) {
    pinned = null;
    cachedTarget = null;
    last = (e.composedPath && e.composedPath()[0]) || e.target;
  }
  window.addEventListener('mousedown', track, true);
  window.addEventListener('focusin', track, true);
  window.addEventListener('resize', function () { cachedTarget = null; }, true);
  function up(e) {
    return e.parentElement || (e.parentNode && e.parentNode.host) || null;
  }
  function root() {
    return document.scrollingElement || document.documentElement;
  }
  function walk(node, fn) {
    if (!node) return;
    var w = document.createTreeWalker(node, 1), e;
    while ((e = w.nextNode())) {
      fn(e);
      if (e.shadowRoot) walk(e.shadowRoot, fn);
    }
  }
  function maxOf(el, y) {
    return y ? el.scrollHeight - el.clientHeight : el.scrollWidth - el.clientWidth;
  }
  function ov(el, y) {
    var s = getComputedStyle(el);
    return y ? s.overflowY : s.overflowX;
  }
  function overflowOk(el, y) {
    var o = ov(el, y);
    if (el !== root()) return o === 'auto' || o === 'scroll' || o === 'overlay';
    if (o === 'hidden' || o === 'clip') return false;
    var b = document.body;
    return !(b && b !== el && o === 'visible' && /^(hidden|clip)$/.test(ov(b, y)));
  }
  function cur(el, y) {
    var t = pending.get(el);
    if (t && t.y === y && performance.now() - t.time < 500) return t.pos;
    return y ? el.scrollTop : el.scrollLeft;
  }
  function can(el, y, dir) {
    if (!el || el.nodeType !== 1) return false;
    var m = maxOf(el, y);
    if (m < 1 || !overflowOk(el, y)) return false;
    if (dir === 0) return true;
    var p = cur(el, y);
    return dir > 0 ? p < m - 1 : p > 0;
  }
  function deepAt(x, y) {
    var e = document.elementFromPoint(x, y);
    while (e && e.shadowRoot) {
      var d = e.shadowRoot.elementFromPoint(x, y);
      if (!d || d === e) break;
      e = d;
    }
    return e;
  }
  function area(el) {
    var r = el.getBoundingClientRect();
    var w = Math.min(r.right, innerWidth) - Math.max(r.left, 0);
    var h = Math.min(r.bottom, innerHeight) - Math.max(r.top, 0);
    return w > 0 && h > 0 ? w * h : 0;
  }
  function largest(y, dir) {
    var best = null, ba = 0;
    walk(document.documentElement, function (e) {
      if (maxOf(e, y) < 1 || !can(e, y, dir)) return;
      var a = area(e);
      if (a > ba) { ba = a; best = e; }
    });
    return best;
  }
  function target(y, dir) {
    var r = root(), starts = [];
    if (pinned && pinned.isConnected && area(pinned) > 0 && can(pinned, y, 0))
      return pinned;
    // WHY: Cache the resolved scroll target for ~500 ms across repeated j/k
    // keypresses to skip elementFromPoint + ancestor getComputedStyle walks;
    // invalidated on disconnect, boundary hit, input, resize, or target cycle.
    if (cachedTarget && cacheY === y && performance.now() - cacheTime < 500 &&
        cachedTarget.isConnected && can(cachedTarget, y, dir))
      return cachedTarget;
    if (last && last.isConnected && area(last) > 0) starts.push(last);
    starts.push(deepAt(innerWidth / 2, innerHeight / 2));
    var found = null;
    for (var i = 0; i < starts.length && !found; i++)
      for (var e = starts[i]; e && e !== r && e !== document.body; e = up(e))
        if (can(e, y, dir)) { found = e; break; }
    if (!found) {
      if (can(r, y, dir)) {
        found = r;
      } else if (can(r, y, 0)) {
        // WHY: If root itself is scrollable on this axis and simply at its
        // top/bottom boundary, return root directly instead of running an O(N)
        // full-DOM TreeWalker in largest().
        found = r;
      } else {
        found = largest(y, dir) || (dir ? target(y, 0) : r);
      }
    }
    if (found && found !== pinned && can(found, y, 0)) {
      cachedTarget = found;
      cacheY = y;
      cacheTime = performance.now();
    }
    return found;
  }
  function scroll(axis, n, unit) {
    var y = axis === 'y', dir = n > 0 ? 1 : n < 0 ? -1 : 0;
    var el = target(y, dir), r = root();
    if (!el) return '';
    var size = el === r ? (y ? innerHeight : innerWidth)
        : (y ? el.clientHeight : el.clientWidth);
    var d = unit === 'page' ? n * size : unit === 'max' ? n * 1e9 : n;
    var to = Math.max(0, Math.min(maxOf(el, y), Math.round(cur(el, y) + d)));
    pending.set(el, {y: y, pos: to, time: performance.now()});
    var o = {behavior: 'smooth'};
    o[y ? 'top' : 'left'] = to;
    el.scrollTo(o);
    return el === r ? 'window' : (el.id || el.tagName.toLowerCase());
  }
  function scrollables() {
    var list = [], seen = new Set(), r = root();
    function add(e) {
      if (!e || seen.has(e)) return;
      if (area(e) > 0 && (can(e, true, 0) || can(e, false, 0))) {
        seen.add(e);
        list.push(e);
      }
    }
    add(r);
    walk(document.documentElement, add);
    return list;
  }
  function flash(el) {
    if (flashEl) { flashEl.remove(); flashEl = null; }
    clearTimeout(flashTimer);
    var rc = el === root()
      ? {left: 0, top: 0, width: innerWidth, height: innerHeight}
      : el.getBoundingClientRect();
    var d = document.createElement('div');
    d.setAttribute('ewescrollflash', '');
    d.style.cssText = 'position:fixed!important;pointer-events:none!important;z-index:2147483647!important;' +
      'box-sizing:border-box!important;border:2px solid #c38a22!important;background:rgba(255,247,133,0.12)!important;' +
      'left:' + Math.max(0, rc.left) + 'px!important;top:' + Math.max(0, rc.top) + 'px!important;' +
      'width:' + Math.min(innerWidth, rc.width) + 'px!important;height:' + Math.min(innerHeight, rc.height) + 'px!important;';
    document.documentElement.appendChild(d);
    flashEl = d;
    flashTimer = setTimeout(function () { if (flashEl) { flashEl.remove(); flashEl = null; } }, 450);
  }
  function cycleScroller(step) {
    var list = scrollables();
    if (!list.length) return '';
    var curEl = (pinned && list.indexOf(pinned) >= 0) ? pinned
      : (target(true, 0) || target(false, 0));
    var idx = list.indexOf(curEl), n = list.length;
    var next = idx < 0 ? 0 : (idx + ((step || 1) % n) + n) % n;
    pinned = list[next];
    cachedTarget = null;
    flash(pinned);
    return pinned === root() ? 'window' : (pinned.id || pinned.tagName.toLowerCase());
  }
  function save() {
    saved = [];
    walk(document.documentElement, function (e) {
      if (e.scrollTop || e.scrollLeft || maxOf(e, true) > 0 || maxOf(e, false) > 0)
        saved.push([e, e.scrollLeft, e.scrollTop]);
    });
    var r = root();
    if (r) saved.push([r, r.scrollLeft, r.scrollTop]);
    return saved.length;
  }
  function restore() {
    if (!saved) return false;
    saved.forEach(function (s) { s[0].scrollLeft = s[1]; s[0].scrollTop = s[2]; });
    saved = null;
    return true;
  }
  window.__ecefScroll = Object.freeze({
    scroll: scroll,
    cycleScroller: cycleScroller,
    scrollables: function () {
      return scrollables().map(function (el) {
        return el === root() ? 'window' : (el.id || el.tagName.toLowerCase());
      });
    },
    save: save,
    restore: restore
  });
})();
"
  "Isolated-world JavaScript helper implementing smart container scrolling.
Defines `window.__ecefScroll' once per page in `ecef--internal-world'.")

(defvar-local ecef-scroll--installed-id nil
  "View ID on which `ecef-scroll--js' user script has been installed.")

(defun ecef-scroll--install-script (view-id)
  "Register `ecef-scroll--js' as a world-1 user script on VIEW-ID."
  (when view-id
    (ecef--add-user-script view-id ecef-scroll--js
                          ecef--internal-world "document_ready" nil)))

(defun ecef-scroll-init (&optional view-id)
  "Ensure `ecef-scroll--js' is installed in VIEW-ID (default: current buffer)."
  (let* ((id (or view-id ecef--id))
         (buf (and id (boundp 'ecef--views) (hash-table-p ecef--views)
                   (gethash id ecef--views))))
    (when id
      (let ((already (if (buffer-live-p buf)
                         (eq (buffer-local-value 'ecef-scroll--installed-id buf) id)
                       (eq ecef-scroll--installed-id id))))
        (unless already
          (if (buffer-live-p buf)
              (with-current-buffer buf
                (setq ecef-scroll--installed-id id))
            (setq ecef-scroll--installed-id id))
          (ecef-scroll--install-script id)
          ;; Also inject into the currently loaded document immediately.
          (ecef--eval-js id ecef-scroll--js nil ecef--internal-world))))))

(defun ecef-scroll--after-sync-scripts (view-id)
  "Re-install `ecef-scroll--js' after `ecef--sync-user-scripts' clears VIEW-ID."
  (let ((buf (and view-id (boundp 'ecef--views) (hash-table-p ecef--views)
                  (gethash view-id ecef--views))))
    (when (and buf (buffer-live-p buf)
               (eq (buffer-local-value 'ecef-scroll--installed-id buf) view-id))
      (ecef-scroll--install-script view-id))))

(defun ecef-scroll--call (form &optional view-id callback)
  "Evaluate `window.__ecefScroll.FORM' in VIEW-ID's isolated world.
VIEW-ID defaults to the current buffer's view.  If CALLBACK is non-nil,
it is invoked with (VALUE ERROR) when the JS result arrives."
  (let ((id (or view-id ecef--id)))
    (when id
      (ecef-scroll-init id)
      (ecef--eval-js
       id
       (format "window.__ecefScroll ? window.__ecefScroll.%s : ''" form)
       callback ecef--internal-world))))

(defun ecef--scroll (axis amount unit &optional view-id callback)
  "Scroll VIEW-ID along AXIS (\"x\" or \"y\") by AMOUNT UNITs.
UNIT is \"px\" (CSS pixels), \"page\" (height or width of the scrolled
container), or \"max\" (to the start or end).  Like Vimium,
scrolls the scrollable element around the last clicked or focused
element, else the one at the viewport center, else the root document,
else the largest visible scrollable element."
  (ecef-scroll--call
   (format "scroll('%s',%s,'%s')" axis amount unit)
   view-id callback))

;;;; Interactive Scroll Commands

(defmacro ecef-scroll--def (name axis step unit doc)
  "Define scroll command NAME along AXIS by N * STEP in UNIT with DOC."
  `(defun ,name (&optional n)
     ,doc
     (interactive "p")
     (ecef--scroll ,axis (* (or n 1) ,step) ,unit)))

(ecef-scroll--def ecef-scroll-down "y" ecef-scroll-step "px"
                 "Scroll the page down by N lines of `ecef-scroll-step' pixels.")
(ecef-scroll--def ecef-scroll-up "y" (- ecef-scroll-step) "px"
                 "Scroll the page up by N lines of `ecef-scroll-step' pixels.")
(defalias 'ecef-scroll-line-down #'ecef-scroll-down)
(defalias 'ecef-scroll-line-up #'ecef-scroll-up)

(ecef-scroll--def ecef-scroll-right "x" ecef-scroll-step "px"
                 "Scroll the page right by N steps of `ecef-scroll-step' pixels.")
(ecef-scroll--def ecef-scroll-left "x" (- ecef-scroll-step) "px"
                 "Scroll the page left by N steps of `ecef-scroll-step' pixels.")

(ecef-scroll--def ecef-scroll-half-page-down "y" 0.5 "page"
                 "Scroll the page down by N half pages.")
(ecef-scroll--def ecef-scroll-half-page-up "y" -0.5 "page"
                 "Scroll the page up by N half pages.")

(ecef-scroll--def ecef-scroll-page-down "y" ecef-scroll-page-fraction "page"
                 "Scroll the page down by N pages (see `ecef-scroll-page-fraction').")
(ecef-scroll--def ecef-scroll-page-up "y" (- ecef-scroll-page-fraction) "page"
                 "Scroll the page up by N pages (see `ecef-scroll-page-fraction').")

(defun ecef-scroll-top (&optional view-id)
  "Scroll VIEW-ID (default: current buffer) to the very top."
  (interactive)
  (ecef--scroll "y" -1 "max" view-id))

(defun ecef-scroll-bottom (&optional view-id)
  "Scroll VIEW-ID (default: current buffer) to the very bottom."
  (interactive)
  (ecef--scroll "y" 1 "max" view-id))

(defun ecef-scroll-cycle-target (&optional n)
  "Cycle the active scrollable container forward by N (default 1)."
  (interactive "p")
  (ecef-scroll--call
   (format "cycleScroller(%d)" (or n 1))
   nil
   (lambda (name err)
     (cond
      (err (message "Scroll target error: %s" err))
      ((and (stringp name) (not (string-empty-p name)))
       (message "Scroll target: %s" name))
      (t (message "No scrollable container"))))))

;;;; Two-Way Clipboard & Yank

(defvar ecef-scroll--last-clip-pid nil
  "Host PID for which `ecef-scroll--last-clip-text' was sent.")

(defvar ecef-scroll--last-clip-text nil
  "Last `kill-ring' string synced to the host via `ecef--sync-clipboard'.")

(defvar ecef-scroll--last-kill-head nil
  "Exact `car' of `kill-ring' last synced or pulled via `ecef-scroll'.")

(defun ecef--callback-clipboard (text)
  "Push TEXT copied from the browser onto `kill-ring' silently."
  (when (and (stringp text) (not (string-empty-p text)))
    (unless (equal text (and kill-ring
                             (substring-no-properties (car kill-ring))))
      (let ((interprogram-cut-function nil))
        (kill-new text)))
    ;; Record the pulled text and kill-ring head so re-entering insert mode
    ;; does not overwrite Chromium-owned rich HTML/PNG clipboard flavors.
    (setq ecef-scroll--last-clip-pid (and (boundp 'ecef--hello-info)
                                          (plist-get ecef--hello-info :pid))
          ecef-scroll--last-clip-text text
          ecef-scroll--last-kill-head (car kill-ring))))

(defun ecef--sync-clipboard (&optional view-id)
  "Sync the latest `kill-ring' or system clipboard text into VIEW-ID."
  (let ((id (or view-id ecef--id))
        (text (ignore-errors (current-kill 0 t)))
        (pid (and (boundp 'ecef--hello-info)
                  (plist-get ecef--hello-info :pid))))
    (when (and id (stringp text) kill-ring)
      (let ((plain (substring-no-properties text))
            (head (car kill-ring)))
        (unless (or (and (eq pid ecef-scroll--last-clip-pid)
                         (eq head ecef-scroll--last-kill-head))
                    (and (eq pid ecef-scroll--last-clip-pid)
                         (stringp ecef-scroll--last-clip-text)
                         (string= plain ecef-scroll--last-clip-text)))
          (setq ecef-scroll--last-clip-pid pid
                ecef-scroll--last-clip-text plain
                ecef-scroll--last-kill-head head)
          (unless (and (eq (framep (selected-frame)) 'x)
                       (equal (ignore-errors (gui-get-selection 'CLIPBOARD))
                              plain))
            (ecef--send id ecef--cmd-clipboard
                        (list :text plain :paste :false))))))))

(defun ecef--pull-clipboard ()
  "Pull system clipboard text into `kill-ring' if it changed."
  (when (functionp interprogram-paste-function)
    (let ((text (ignore-errors (funcall interprogram-paste-function))))
      (when (stringp text)
        (ecef--callback-clipboard text)))))

(defun ecef-yank (&optional view-id)
  "Paste the latest `kill-ring' text into the focused field of VIEW-ID."
  (interactive)
  (let ((id (or view-id ecef--id))
        (text (ignore-errors (current-kill 0 t))))
    (unless id
      (user-error "No ecef view in this buffer"))
    (when (stringp text)
      (ecef--send id ecef--cmd-clipboard
                 (list :text (substring-no-properties text)
                       :paste t)))))

(defun ecef-scroll--after-set-insert (val)
  "Keep clipboard synchronized when entering or leaving insert mode.
When VAL is non-nil, push the latest Emacs `kill-ring' entry to the
browser clipboard so native paste works in insert mode; when VAL is
nil, pull any browser clipboard text into `kill-ring'."
  (if val
      (ignore-errors (ecef--sync-clipboard))
    (ecef--pull-clipboard)))

;;;; Hooks and Advice

(when (fboundp 'ecef--sync-user-scripts)
  (advice-add 'ecef--sync-user-scripts :after #'ecef-scroll--after-sync-scripts))

(when (fboundp 'ecef--set-insert)
  (advice-add 'ecef--set-insert :after #'ecef-scroll--after-set-insert))

(provide 'ecef-scroll)
;;; ecef-scroll.el ends here
